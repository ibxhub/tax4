package auth

import (
	"strings"
	"testing"
	"time"

	"github.com/golang-jwt/jwt/v5"
)

func testService(t *testing.T) *Service {
	t.Helper()
	return NewService(Config{
		OktaIssuer:       "https://example.okta.com/oauth2/default",
		OktaClientID:     "client",
		OktaClientSecret: "secret",
		RedirectURI:      "http://localhost:8080/auth/callback",
		JWTSecret:        "test-secret-at-least-32-bytes-long-xxxx",
		JWTTTL:           1 * time.Hour,
	})
}

func TestMintAndParseJWT_RoundTrip(t *testing.T) {
	t.Parallel()
	s := testService(t)
	tok, err := s.MintJWT("user@infoblox.com", "User One")
	if err != nil {
		t.Fatalf("MintJWT: %v", err)
	}
	claims, err := s.ParseJWT(tok)
	if err != nil {
		t.Fatalf("ParseJWT: %v", err)
	}
	if claims.Email != "user@infoblox.com" {
		t.Errorf("Email=%q, want %q", claims.Email, "user@infoblox.com")
	}
	if claims.Name != "User One" {
		t.Errorf("Name=%q, want %q", claims.Name, "User One")
	}
	if claims.Subject != "user@infoblox.com" {
		t.Errorf("Subject=%q, want %q", claims.Subject, "user@infoblox.com")
	}
}

func TestParseJWT_RejectsWrongSecret(t *testing.T) {
	t.Parallel()
	s1 := testService(t)
	tok, err := s1.MintJWT("u@x.com", "")
	if err != nil {
		t.Fatalf("MintJWT: %v", err)
	}
	s2 := NewService(Config{JWTSecret: "different-secret-also-long-xxxxxxx", JWTTTL: time.Hour})
	if _, err := s2.ParseJWT(tok); err == nil {
		t.Fatal("expected ParseJWT to reject token signed with a different secret")
	}
}

func TestParseJWT_RejectsExpired(t *testing.T) {
	t.Parallel()
	s := NewService(Config{JWTSecret: "secret-secret-secret-secret-xxxx", JWTTTL: -1 * time.Second})
	tok, err := s.MintJWT("u@x.com", "")
	if err != nil {
		t.Fatalf("MintJWT: %v", err)
	}
	if _, err := s.ParseJWT(tok); err == nil {
		t.Fatal("expected ParseJWT to reject an expired token")
	}
}

func TestParseJWT_RejectsAlgNone(t *testing.T) {
	t.Parallel()
	s := testService(t)
	tok := jwt.NewWithClaims(jwt.SigningMethodNone, &UserClaims{
		Email: "attacker@x.com",
		RegisteredClaims: jwt.RegisteredClaims{
			ExpiresAt: jwt.NewNumericDate(time.Now().Add(time.Hour)),
		},
	})
	raw, err := tok.SignedString(jwt.UnsafeAllowNoneSignatureType)
	if err != nil {
		t.Fatalf("sign none: %v", err)
	}
	if _, err := s.ParseJWT(raw); err == nil {
		t.Fatal("expected ParseJWT to reject alg=none tokens")
	}
}

func TestExtractBearer(t *testing.T) {
	t.Parallel()
	cases := []struct{ in, want string }{
		{"Bearer abc.def.ghi", "abc.def.ghi"},
		{"Bearer   spaced  ", "spaced"},
		{"bearer lowercase", ""},
		{"", ""},
		{"Token abc", ""},
	}
	for _, tc := range cases {
		if got := extractBearer(tc.in); got != tc.want {
			t.Errorf("extractBearer(%q)=%q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestParseIDToken_ExtractsEmailFromPayload(t *testing.T) {
	t.Parallel()
	// base64url of {"email":"u@infoblox.com","name":"U One"} with header/sig stubbed.
	raw := "header." + base64URL(`{"email":"u@infoblox.com","name":"U One"}`) + ".sig"
	email, name, err := parseIDToken(raw)
	if err != nil {
		t.Fatalf("parseIDToken: %v", err)
	}
	if email != "u@infoblox.com" || name != "U One" {
		t.Errorf("got email=%q name=%q", email, name)
	}
}

func TestParseIDToken_FallsBackToPreferredUsername(t *testing.T) {
	t.Parallel()
	raw := "header." + base64URL(`{"preferred_username":"fallback@x.com"}`) + ".sig"
	email, _, err := parseIDToken(raw)
	if err != nil {
		t.Fatalf("parseIDToken: %v", err)
	}
	if email != "fallback@x.com" {
		t.Errorf("email=%q, want fallback@x.com", email)
	}
}

func TestStateLifecycle(t *testing.T) {
	t.Parallel()
	s := testService(t)
	st, err := s.newState()
	if err != nil {
		t.Fatalf("newState: %v", err)
	}
	if !s.consumeState(st) {
		t.Fatal("first consume should succeed")
	}
	if s.consumeState(st) {
		t.Fatal("second consume should fail (single-use)")
	}
	if s.consumeState("not-a-state") {
		t.Fatal("unknown state should not be accepted")
	}
}

func TestConfig_Configured(t *testing.T) {
	t.Parallel()
	c := Config{
		OktaIssuer: "x", OktaClientID: "x", OktaClientSecret: "x",
		RedirectURI: "x", JWTSecret: "x",
	}
	if !c.Configured() {
		t.Fatal("expected Configured()=true when all fields present")
	}
	c.JWTSecret = ""
	if c.Configured() {
		t.Fatal("expected Configured()=false when JWTSecret empty")
	}
}

// helpers

func base64URL(s string) string {
	const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
	var out strings.Builder
	b := []byte(s)
	for i := 0; i < len(b); i += 3 {
		var n uint32
		var pad int
		switch len(b) - i {
		case 1:
			n = uint32(b[i]) << 16
			pad = 2
		case 2:
			n = uint32(b[i])<<16 | uint32(b[i+1])<<8
			pad = 1
		default:
			n = uint32(b[i])<<16 | uint32(b[i+1])<<8 | uint32(b[i+2])
		}
		out.WriteByte(alphabet[(n>>18)&0x3f])
		out.WriteByte(alphabet[(n>>12)&0x3f])
		if pad < 2 {
			out.WriteByte(alphabet[(n>>6)&0x3f])
		}
		if pad < 1 {
			out.WriteByte(alphabet[n&0x3f])
		}
	}
	return out.String()
}
