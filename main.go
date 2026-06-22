package main

import (
	"log"
	"net/http"

	"fullstack-1/auth"
	"fullstack-1/handlers"
)

func main() {
	cfg, err := auth.LoadConfig()
	if err != nil {
		log.Fatalf("auth config: %v", err)
	}
	authSvc := auth.NewService(cfg)

	mux := http.NewServeMux()

	fs := http.FileServer(http.Dir("static"))
	mux.Handle("/static/", http.StripPrefix("/static/", fs))

	mux.HandleFunc("/auth/login", authSvc.LoginHandler)
	mux.HandleFunc("/auth/callback", authSvc.CallbackHandler)

	mux.HandleFunc("/", handlers.HomeHandler)
	mux.HandleFunc("/api/calculate", authSvc.RequireJWT(handlers.CalculateHandler))

	log.Println("Server started at http://localhost:8080")
	if err := http.ListenAndServe(":8080", mux); err != nil {
		log.Fatal(err)
	}
}
