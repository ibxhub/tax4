package auth

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestLoginHandler_RedirectsToOkta(t *testing.T) {
	t.Parallel()
	s := testService(t)
	rr := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/auth/login", nil)

	s.LoginHandler(rr, req)
	if rr.Code != http.StatusFound {
		t.Fatalf("status=%d, want 302", rr.Code)
	}
	loc, err := url.Parse(rr.Header().Get("Location"))
	if err != nil {
		t.Fatalf("invalid Location: %v", err)
	}
	if !strings.HasPrefix(loc.String(), s.cfg.OktaIssuer+"/v1/authorize?") {
		t.Errorf("Location=%q, missing Okta authorize prefix", loc.String())
	}
	q := loc.Query()
	for _, key := range []string{"client_id", "response_type", "scope", "redirect_uri", "state"} {
		if q.Get(key) == "" {
			t.Errorf("authorize URL missing %s", key)
		}
	}
	if q.Get("response_type") != "code" {
		t.Errorf("response_type=%q, want code", q.Get("response_type"))
	}
}

func TestRequireJWT(t *testing.T) {
	t.Parallel()
	s := testService(t)

	var sawUser string
	protected := s.RequireJWT(func(w http.ResponseWriter, r *http.Request) {
		u, ok := UserFromContext(r.Context())
		if !ok {
			t.Fatal("UserFromContext returned no user")
		}
		sawUser = u.Email
		w.WriteHeader(http.StatusOK)
	})

	t.Run("no header: 401", func(t *testing.T) {
		rr := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "/api/x", nil)
		protected(rr, req)
		if rr.Code != http.StatusUnauthorized {
			t.Fatalf("status=%d, want 401", rr.Code)
		}
	})

	t.Run("malformed bearer: 401", func(t *testing.T) {
		rr := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "/api/x", nil)
		req.Header.Set("Authorization", "Bearer not-a-jwt")
		protected(rr, req)
		if rr.Code != http.StatusUnauthorized {
			t.Fatalf("status=%d, want 401", rr.Code)
		}
	})

	t.Run("valid bearer: passes through and attaches user", func(t *testing.T) {
		tok, err := s.MintJWT("alice@infoblox.com", "Alice")
		if err != nil {
			t.Fatalf("MintJWT: %v", err)
		}
		rr := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "/api/x", nil)
		req.Header.Set("Authorization", "Bearer "+tok)
		protected(rr, req)
		if rr.Code != http.StatusOK {
			t.Fatalf("status=%d, want 200", rr.Code)
		}
		if sawUser != "alice@infoblox.com" {
			t.Errorf("user=%q, want alice@infoblox.com", sawUser)
		}
	})
}

func TestCallbackHandler_HappyPath(t *testing.T) {
	t.Parallel()
	// Mock Okta /v1/token returning an id_token with a known email.
	idToken := "header." + base64URL(`{"email":"bob@infoblox.com","name":"Bob"}`) + ".sig"

	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/token" {
			http.NotFound(w, r)
			return
		}
		_ = r.ParseForm()
		if r.PostForm.Get("grant_type") != "authorization_code" {
			http.Error(w, "bad grant_type", http.StatusBadRequest)
			return
		}
		if r.PostForm.Get("code") != "good-code" {
			http.Error(w, "bad code", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"access_token": "access",
			"id_token":     idToken,
			"token_type":   "Bearer",
			"expires_in":   3600,
		})
	}))
	defer mock.Close()

	s := NewService(Config{
		OktaIssuer:       mock.URL,
		OktaClientID:     "client",
		OktaClientSecret: "secret",
		RedirectURI:      "http://localhost:8080/auth/callback",
		JWTSecret:        "test-secret-at-least-32-bytes-long",
		JWTTTL:           time.Hour,
	})

	state, err := s.newState()
	if err != nil {
		t.Fatalf("newState: %v", err)
	}

	rr := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/auth/callback?code=good-code&state="+state, nil)
	s.CallbackHandler(rr, req)

	if rr.Code != http.StatusFound {
		t.Fatalf("status=%d, want 302; body=%s", rr.Code, rr.Body.String())
	}
	loc, err := url.Parse(rr.Header().Get("Location"))
	if err != nil {
		t.Fatalf("invalid Location: %v", err)
	}
	if loc.Path != "/" {
		t.Errorf("Location path=%q, want /", loc.Path)
	}
	jwtParam := loc.Query().Get("jwt")
	if jwtParam == "" {
		t.Fatal("expected jwt query param on redirect")
	}
	claims, err := s.ParseJWT(jwtParam)
	if err != nil {
		t.Fatalf("minted JWT did not parse: %v", err)
	}
	if claims.Email != "bob@infoblox.com" {
		t.Errorf("email=%q, want bob@infoblox.com", claims.Email)
	}
}

func TestCallbackHandler_BadRequests(t *testing.T) {
	t.Parallel()
	s := testService(t)

	cases := []struct {
		name   string
		query  string
		status int
	}{
		{"missing code and state", "", http.StatusBadRequest},
		{"missing state", "?code=abc", http.StatusBadRequest},
		{"unknown state", "?code=abc&state=never-issued", http.StatusBadRequest},
		{"okta error param", "?error=access_denied", http.StatusBadGateway},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			rr := httptest.NewRecorder()
			req := httptest.NewRequest(http.MethodGet, "/auth/callback"+tc.query, nil)
			s.CallbackHandler(rr, req)
			if rr.Code != tc.status {
				t.Fatalf("status=%d, want %d; body=%s", rr.Code, tc.status, rr.Body.String())
			}
		})
	}
}

func TestExchangeCode_OktaError(t *testing.T) {
	t.Parallel()
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"error":             "invalid_grant",
			"error_description": "code expired",
		})
	}))
	defer mock.Close()

	s := NewService(Config{
		OktaIssuer:       mock.URL,
		OktaClientID:     "c",
		OktaClientSecret: "s",
		RedirectURI:      "http://localhost/auth/callback",
		JWTSecret:        "x-x-x-x-x-x-x-x-x-x-x-x-x-x-x-x",
		JWTTTL:           time.Hour,
	})

	_, err := s.exchangeCode(context.Background(), "any")
	if err == nil {
		t.Fatal("expected exchangeCode to fail with Okta error response")
	}
	if !strings.Contains(err.Error(), "invalid_grant") {
		t.Errorf("error %q does not mention invalid_grant", err.Error())
	}
}

func TestLoadConfig_FromEnv(t *testing.T) {
	dir := t.TempDir()
	cwd, _ := os.Getwd()
	t.Cleanup(func() { _ = os.Chdir(cwd) })
	if err := os.Chdir(dir); err != nil {
		t.Fatalf("chdir: %v", err)
	}

	t.Setenv("OKTA_ISSUER", "https://x.okta.com")
	t.Setenv("OKTA_CLIENT_ID", "cid")
	t.Setenv("OKTA_CLIENT_SECRET", "csec")
	t.Setenv("OKTA_REDIRECT_URI", "http://localhost/cb")
	t.Setenv("JWT_SECRET", "jwt-secret-jwt-secret-jwt-secret")
	t.Setenv("JWT_TTL_HOURS", "4")

	cfg, err := LoadConfig()
	if err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	if cfg.OktaIssuer != "https://x.okta.com" {
		t.Errorf("OktaIssuer=%q", cfg.OktaIssuer)
	}
	if cfg.JWTTTL != 4*time.Hour {
		t.Errorf("JWTTTL=%v, want 4h", cfg.JWTTTL)
	}
}

func TestLoadConfig_FromFile(t *testing.T) {
	dir := t.TempDir()
	secretsPath := filepath.Join(dir, "secrets.json")
	body := `{
	  "okta_issuer": "https://from-file.okta.com",
	  "okta_client_id": "fid",
	  "okta_client_secret": "fsec",
	  "redirect_uri": "http://localhost/cb",
	  "jwt_secret": "from-file-jwt-secret-from-file-jwt"
	}`
	if err := os.WriteFile(secretsPath, []byte(body), 0o600); err != nil {
		t.Fatalf("write secrets.json: %v", err)
	}
	cwd, _ := os.Getwd()
	t.Cleanup(func() { _ = os.Chdir(cwd) })
	if err := os.Chdir(dir); err != nil {
		t.Fatalf("chdir: %v", err)
	}

	for _, k := range []string{"OKTA_ISSUER", "OKTA_CLIENT_ID", "OKTA_CLIENT_SECRET", "OKTA_REDIRECT_URI", "JWT_SECRET", "JWT_TTL_HOURS"} {
		t.Setenv(k, "")
	}
	cfg, err := LoadConfig()
	if err != nil {
		t.Fatalf("LoadConfig: %v", err)
	}
	if cfg.OktaIssuer != "https://from-file.okta.com" {
		t.Errorf("OktaIssuer=%q, want value from secrets.json", cfg.OktaIssuer)
	}
	if cfg.JWTTTL != 8*time.Hour {
		t.Errorf("JWTTTL=%v, want 8h default", cfg.JWTTTL)
	}
}

func TestLoadConfig_MissingFields(t *testing.T) {
	dir := t.TempDir()
	cwd, _ := os.Getwd()
	t.Cleanup(func() { _ = os.Chdir(cwd) })
	if err := os.Chdir(dir); err != nil {
		t.Fatalf("chdir: %v", err)
	}
	for _, k := range []string{"OKTA_ISSUER", "OKTA_CLIENT_ID", "OKTA_CLIENT_SECRET", "OKTA_REDIRECT_URI", "JWT_SECRET", "JWT_TTL_HOURS"} {
		t.Setenv(k, "")
	}
	if _, err := LoadConfig(); err == nil {
		t.Fatal("expected LoadConfig to fail when no env vars or secrets.json present")
	}
}

func TestParseTTL(t *testing.T) {
	t.Parallel()
	if parseTTL("") != 0 {
		t.Error("empty -> 0")
	}
	if parseTTL("abc") != 0 {
		t.Error("non-numeric -> 0")
	}
	if parseTTL("-1") != 0 {
		t.Error("negative -> 0")
	}
	if parseTTL("3") != 3*time.Hour {
		t.Error("3 -> 3h")
	}
}
