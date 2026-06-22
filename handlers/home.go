package handlers

import (
	"html/template"
	"net/http"
	"sync"
)

var (
	homeTmplOnce sync.Once
	homeTmpl     *template.Template
	homeTmplErr  error
)

func loadHomeTmpl() (*template.Template, error) {
	homeTmplOnce.Do(func() {
		homeTmpl, homeTmplErr = template.ParseFiles(
			"templates/base.html",
			"templates/index.html",
		)
	})
	return homeTmpl, homeTmplErr
}

func HomeHandler(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	tmpl, err := loadHomeTmpl()
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	data := map[string]any{
		"Title": "Tax Calculator — IT AI Practice",
	}
	if err := tmpl.ExecuteTemplate(w, "base", data); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
	}
}
