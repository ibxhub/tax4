package auth

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"time"
)

type Config struct {
	OktaIssuer       string        `json:"okta_issuer"`
	OktaClientID     string        `json:"okta_client_id"`
	OktaClientSecret string        `json:"okta_client_secret"`
	RedirectURI      string        `json:"redirect_uri"`
	JWTSecret        string        `json:"jwt_secret"`
	JWTTTL           time.Duration `json:"-"`
}

func (c Config) Configured() bool {
	return c.OktaIssuer != "" &&
		c.OktaClientID != "" &&
		c.OktaClientSecret != "" &&
		c.RedirectURI != "" &&
		c.JWTSecret != ""
}

func LoadConfig() (Config, error) {
	cfg := Config{
		OktaIssuer:       os.Getenv("OKTA_ISSUER"),
		OktaClientID:     os.Getenv("OKTA_CLIENT_ID"),
		OktaClientSecret: os.Getenv("OKTA_CLIENT_SECRET"),
		RedirectURI:      os.Getenv("OKTA_REDIRECT_URI"),
		JWTSecret:        os.Getenv("JWT_SECRET"),
	}
	cfg.JWTTTL = parseTTL(os.Getenv("JWT_TTL_HOURS"))

	if !cfg.Configured() {
		if fileCfg, err := loadFromFile("secrets.json"); err == nil {
			cfg = mergeConfig(cfg, fileCfg)
		}
	}

	if cfg.JWTTTL == 0 {
		cfg.JWTTTL = 8 * time.Hour
	}

	if !cfg.Configured() {
		return cfg, errors.New("auth config not set — provide secrets.json or env vars (OKTA_*, JWT_SECRET)")
	}
	return cfg, nil
}

func parseTTL(s string) time.Duration {
	if s == "" {
		return 0
	}
	h, err := strconv.Atoi(s)
	if err != nil || h <= 0 {
		return 0
	}
	return time.Duration(h) * time.Hour
}

func loadFromFile(path string) (Config, error) {
	var c Config
	b, err := os.ReadFile(path)
	if err != nil {
		return c, fmt.Errorf("read %s: %w", path, err)
	}
	if err := json.Unmarshal(b, &c); err != nil {
		return c, fmt.Errorf("parse %s: %w", path, err)
	}
	return c, nil
}

func mergeConfig(env, file Config) Config {
	pick := func(a, b string) string {
		if a != "" {
			return a
		}
		return b
	}
	return Config{
		OktaIssuer:       pick(env.OktaIssuer, file.OktaIssuer),
		OktaClientID:     pick(env.OktaClientID, file.OktaClientID),
		OktaClientSecret: pick(env.OktaClientSecret, file.OktaClientSecret),
		RedirectURI:      pick(env.RedirectURI, file.RedirectURI),
		JWTSecret:        pick(env.JWTSecret, file.JWTSecret),
		JWTTTL:           env.JWTTTL,
	}
}
