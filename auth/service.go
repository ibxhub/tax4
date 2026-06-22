package auth

import (
	"crypto/rand"
	"encoding/base64"
	"sync"
)

type Service struct {
	cfg    Config
	mu     sync.Mutex
	states map[string]struct{}
}

func NewService(cfg Config) *Service {
	return &Service{
		cfg:    cfg,
		states: map[string]struct{}{},
	}
}

func (s *Service) newState() (string, error) {
	b := make([]byte, 24)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	st := base64.RawURLEncoding.EncodeToString(b)
	s.mu.Lock()
	s.states[st] = struct{}{}
	s.mu.Unlock()
	return st, nil
}

func (s *Service) consumeState(st string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.states[st]; !ok {
		return false
	}
	delete(s.states, st)
	return true
}
