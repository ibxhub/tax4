package auth

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

type tokenResponse struct {
	AccessToken string `json:"access_token"`
	IDToken     string `json:"id_token"`
	TokenType   string `json:"token_type"`
	ExpiresIn   int    `json:"expires_in"`
	Scope       string `json:"scope"`
	Error       string `json:"error"`
	ErrorDesc   string `json:"error_description"`
}

type idTokenClaims struct {
	Email             string `json:"email"`
	PreferredUsername string `json:"preferred_username"`
	Name              string `json:"name"`
	Sub               string `json:"sub"`
}

func (s *Service) LoginHandler(w http.ResponseWriter, r *http.Request) {
	state, err := s.newState()
	if err != nil {
		http.Error(w, "could not start login", http.StatusInternalServerError)
		return
	}
	authURL := strings.TrimRight(s.cfg.OktaIssuer, "/") + "/v1/authorize"
	q := url.Values{}
	q.Set("client_id", s.cfg.OktaClientID)
	q.Set("response_type", "code")
	q.Set("scope", "openid email profile")
	q.Set("redirect_uri", s.cfg.RedirectURI)
	q.Set("state", state)
	http.Redirect(w, r, authURL+"?"+q.Encode(), http.StatusFound)
}

func (s *Service) CallbackHandler(w http.ResponseWriter, r *http.Request) {
	if errParam := r.URL.Query().Get("error"); errParam != "" {
		http.Error(w, "okta error: "+errParam, http.StatusBadGateway)
		return
	}
	code := r.URL.Query().Get("code")
	state := r.URL.Query().Get("state")
	if code == "" || state == "" {
		http.Error(w, "missing code or state", http.StatusBadRequest)
		return
	}
	if !s.consumeState(state) {
		http.Error(w, "invalid state", http.StatusBadRequest)
		return
	}

	tok, err := s.exchangeCode(r.Context(), code)
	if err != nil {
		http.Error(w, "code exchange failed: "+err.Error(), http.StatusBadGateway)
		return
	}
	email, name, err := parseIDToken(tok.IDToken)
	if err != nil {
		http.Error(w, "could not parse id_token: "+err.Error(), http.StatusBadGateway)
		return
	}
	if email == "" {
		http.Error(w, "id_token missing email", http.StatusBadGateway)
		return
	}

	signed, err := s.MintJWT(email, name)
	if err != nil {
		http.Error(w, "could not mint session token", http.StatusInternalServerError)
		return
	}
	http.Redirect(w, r, "/?jwt="+url.QueryEscape(signed), http.StatusFound)
}

func (s *Service) exchangeCode(ctx context.Context, code string) (*tokenResponse, error) {
	tokenURL := strings.TrimRight(s.cfg.OktaIssuer, "/") + "/v1/token"
	form := url.Values{}
	form.Set("grant_type", "authorization_code")
	form.Set("code", code)
	form.Set("redirect_uri", s.cfg.RedirectURI)
	form.Set("client_id", s.cfg.OktaClientID)
	form.Set("client_secret", s.cfg.OktaClientSecret)

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")

	client := &http.Client{Timeout: 10 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	var t tokenResponse
	if err := json.Unmarshal(body, &t); err != nil {
		return nil, fmt.Errorf("decode token response: %w (body=%s)", err, body)
	}
	if t.Error != "" {
		return nil, fmt.Errorf("okta token error: %s — %s", t.Error, t.ErrorDesc)
	}
	if t.IDToken == "" {
		return nil, fmt.Errorf("okta token response missing id_token")
	}
	return &t, nil
}

func parseIDToken(raw string) (email, name string, err error) {
	parts := strings.Split(raw, ".")
	if len(parts) != 3 {
		return "", "", fmt.Errorf("malformed id_token")
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return "", "", fmt.Errorf("decode payload: %w", err)
	}
	var c idTokenClaims
	if err := json.Unmarshal(payload, &c); err != nil {
		return "", "", fmt.Errorf("parse claims: %w", err)
	}
	email = c.Email
	if email == "" {
		email = c.PreferredUsername
	}
	name = c.Name
	return email, name, nil
}
