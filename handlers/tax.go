package handlers

import (
	"encoding/json"
	"fmt"
	"math"
	"net/http"
)

type calcRequest struct {
	Gross       float64 `json:"gross"`
	HRAReceived float64 `json:"hraReceived"`
	RentPaid    float64 `json:"rentPaid"`
	Metro       bool    `json:"metro"`
	BasicSalary float64 `json:"basicSalary"`
	Sec80C      float64 `json:"sec80c"`
	Sec80D      float64 `json:"sec80d"`
	Sec80CCD1B  float64 `json:"sec80ccd1b"`
	HomeLoanInt float64 `json:"homeLoanInt"`
	OtherDed    float64 `json:"otherDed"`
	AgeBand     string  `json:"ageBand"`
}

type regimeResult struct {
	Regime          string             `json:"regime"`
	GrossIncome     float64            `json:"grossIncome"`
	StdDeduction    float64            `json:"stdDeduction"`
	Deductions      map[string]float64 `json:"deductions"`
	TotalDeductions float64            `json:"totalDeductions"`
	TaxableIncome   float64            `json:"taxableIncome"`
	TaxBeforeRebate float64            `json:"taxBeforeRebate"`
	Rebate87A       float64            `json:"rebate87a"`
	TaxAfterRebate  float64            `json:"taxAfterRebate"`
	Cess            float64            `json:"cess"`
	TotalTax        float64            `json:"totalTax"`
	TakeHome        float64            `json:"takeHome"`
	Slabs           []slabBreak        `json:"slabs"`
}

type slabBreak struct {
	Range string  `json:"range"`
	Rate  string  `json:"rate"`
	Tax   float64 `json:"tax"`
}

type calcResponse struct {
	Old         regimeResult `json:"old"`
	New         regimeResult `json:"new"`
	Recommended string       `json:"recommended"`
	Savings     float64      `json:"savings"`
	Suggestions []suggestion `json:"suggestions"`
}

type suggestion struct {
	Title       string  `json:"title"`
	Section     string  `json:"section"`
	Potential   float64 `json:"potential"`
	Description string  `json:"description"`
	Tag         string  `json:"tag"`
}

func CalculateHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req calcRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "invalid request body", http.StatusBadRequest)
		return
	}
	if req.Gross < 0 {
		http.Error(w, "gross income must be non-negative", http.StatusBadRequest)
		return
	}

	hraExempt := hraExemption(req.BasicSalary, req.HRAReceived, req.RentPaid, req.Metro)

	oldRes := computeOldRegime(req, hraExempt)
	newRes := computeNewRegime(req)

	recommended := "new"
	savings := oldRes.TotalTax - newRes.TotalTax
	if newRes.TotalTax > oldRes.TotalTax {
		recommended = "old"
		savings = newRes.TotalTax - oldRes.TotalTax
	}

	resp := calcResponse{
		Old:         oldRes,
		New:         newRes,
		Recommended: recommended,
		Savings:     round2(math.Abs(savings)),
		Suggestions: buildSuggestions(req, hraExempt),
	}

	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(resp); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
	}
}

func hraExemption(basic, hraReceived, rentPaid float64, metro bool) float64 {
	if hraReceived <= 0 || rentPaid <= 0 || basic <= 0 {
		return 0
	}
	pct := 0.4
	if metro {
		pct = 0.5
	}
	rentMinusTen := rentPaid - 0.1*basic
	if rentMinusTen < 0 {
		rentMinusTen = 0
	}
	return round2(math.Min(hraReceived, math.Min(pct*basic, rentMinusTen)))
}

func computeOldRegime(req calcRequest, hraExempt float64) regimeResult {
	stdDed := 50000.0
	d80c := math.Min(req.Sec80C, 150000)
	d80d := math.Min(req.Sec80D, 100000)
	d80ccd1b := math.Min(req.Sec80CCD1B, 50000)
	homeLoan := math.Min(req.HomeLoanInt, 200000)

	deductions := map[string]float64{
		"hraExempt":   hraExempt,
		"sec80c":      d80c,
		"sec80d":      d80d,
		"sec80ccd1b":  d80ccd1b,
		"homeLoanInt": homeLoan,
		"otherDed":    req.OtherDed,
	}
	totalDed := stdDed + hraExempt + d80c + d80d + d80ccd1b + homeLoan + req.OtherDed
	taxable := math.Max(0, req.Gross-totalDed)

	slabs := []slab{
		{0, 250000, 0},
		{250000, 500000, 0.05},
		{500000, 1000000, 0.20},
		{1000000, math.Inf(1), 0.30},
	}
	if req.AgeBand == "senior" {
		slabs = []slab{
			{0, 300000, 0},
			{300000, 500000, 0.05},
			{500000, 1000000, 0.20},
			{1000000, math.Inf(1), 0.30},
		}
	} else if req.AgeBand == "supersenior" {
		slabs = []slab{
			{0, 500000, 0},
			{500000, 1000000, 0.20},
			{1000000, math.Inf(1), 0.30},
		}
	}

	tax, breakdown := applySlabs(taxable, slabs)
	rebate := 0.0
	if taxable <= 500000 {
		rebate = math.Min(tax, 12500)
	}
	afterRebate := tax - rebate
	cess := round2(afterRebate * 0.04)
	total := round2(afterRebate + cess)

	return regimeResult{
		Regime:          "Old Regime",
		GrossIncome:     req.Gross,
		StdDeduction:    stdDed,
		Deductions:      deductions,
		TotalDeductions: round2(totalDed),
		TaxableIncome:   round2(taxable),
		TaxBeforeRebate: round2(tax),
		Rebate87A:       round2(rebate),
		TaxAfterRebate:  round2(afterRebate),
		Cess:            cess,
		TotalTax:        total,
		TakeHome:        round2(req.Gross - total),
		Slabs:           breakdown,
	}
}

func computeNewRegime(req calcRequest) regimeResult {
	stdDed := 75000.0
	deductions := map[string]float64{"standardDeduction": stdDed}
	taxable := math.Max(0, req.Gross-stdDed)

	slabs := []slab{
		{0, 300000, 0},
		{300000, 700000, 0.05},
		{700000, 1000000, 0.10},
		{1000000, 1200000, 0.15},
		{1200000, 1500000, 0.20},
		{1500000, math.Inf(1), 0.30},
	}
	tax, breakdown := applySlabs(taxable, slabs)
	rebate := 0.0
	if taxable <= 700000 {
		rebate = math.Min(tax, 25000)
	}
	afterRebate := tax - rebate
	cess := round2(afterRebate * 0.04)
	total := round2(afterRebate + cess)

	return regimeResult{
		Regime:          "New Regime",
		GrossIncome:     req.Gross,
		StdDeduction:    stdDed,
		Deductions:      deductions,
		TotalDeductions: stdDed,
		TaxableIncome:   round2(taxable),
		TaxBeforeRebate: round2(tax),
		Rebate87A:       round2(rebate),
		TaxAfterRebate:  round2(afterRebate),
		Cess:            cess,
		TotalTax:        total,
		TakeHome:        round2(req.Gross - total),
		Slabs:           breakdown,
	}
}

type slab struct {
	lower, upper, rate float64
}

func applySlabs(taxable float64, slabs []slab) (float64, []slabBreak) {
	var total float64
	var br []slabBreak
	for _, s := range slabs {
		if taxable <= s.lower {
			break
		}
		upper := s.upper
		if taxable < upper {
			upper = taxable
		}
		amt := (upper - s.lower) * s.rate
		total += amt
		label := fmt.Sprintf("₹%s – ₹%s", inr(s.lower), inrUpper(s.upper))
		br = append(br, slabBreak{
			Range: label,
			Rate:  fmt.Sprintf("%.0f%%", s.rate*100),
			Tax:   round2(amt),
		})
	}
	return total, br
}

func buildSuggestions(req calcRequest, hraExempt float64) []suggestion {
	var out []suggestion

	if req.Sec80C < 150000 {
		gap := 150000 - req.Sec80C
		out = append(out, suggestion{
			Title:       "Max out Section 80C",
			Section:     "80C",
			Potential:   round2(gap * 0.30),
			Tag:         "high-impact",
			Description: fmt.Sprintf("You can still invest ₹%s under 80C (ELSS, PPF, EPF, life insurance, tax-saver FD, home loan principal). At 30%% slab this saves up to ₹%s in tax.", inr(gap), inr(round2(gap*0.30))),
		})
	}
	if req.Sec80CCD1B < 50000 {
		gap := 50000 - req.Sec80CCD1B
		out = append(out, suggestion{
			Title:       "Add NPS contribution (80CCD(1B))",
			Section:     "80CCD(1B)",
			Potential:   round2(gap * 0.30),
			Tag:         "extra-deduction",
			Description: fmt.Sprintf("NPS gives an additional ₹50,000 deduction over and above 80C. Investing ₹%s more saves up to ₹%s.", inr(gap), inr(round2(gap*0.30))),
		})
	}
	if req.Sec80D < 25000 {
		gap := 25000 - req.Sec80D
		out = append(out, suggestion{
			Title:       "Buy health insurance (80D)",
			Section:     "80D",
			Potential:   round2(gap * 0.30),
			Tag:         "essential",
			Description: fmt.Sprintf("Health insurance premium for self + family is deductible up to ₹25,000 (₹50,000 if parents are senior citizens). Adding ₹%s of premium saves up to ₹%s.", inr(gap), inr(round2(gap*0.30))),
		})
	}
	if req.HRAReceived > 0 && req.RentPaid == 0 {
		out = append(out, suggestion{
			Title:       "Claim HRA if you pay rent",
			Section:     "HRA",
			Potential:   round2(req.HRAReceived * 0.30),
			Tag:         "verify",
			Description: "You have HRA in your salary but no rent declared. If you pay rent, declare it with your employer — the exempt portion is the minimum of HRA received, 50%/40% of basic, or rent − 10% of basic.",
		})
	}
	if req.HomeLoanInt == 0 && req.Gross > 1000000 {
		out = append(out, suggestion{
			Title:       "Home loan interest deduction",
			Section:     "24(b)",
			Potential:   round2(200000 * 0.30),
			Tag:         "long-term",
			Description: "Self-occupied home loan interest is deductible up to ₹2,00,000 a year. Combined with 80C principal repayment, a home loan is one of the largest tax shields available.",
		})
	}
	if req.Gross > 700000 && req.Gross <= 1500000 {
		out = append(out, suggestion{
			Title:       "Compare regimes every year",
			Section:     "Regime",
			Potential:   0,
			Tag:         "tip",
			Description: "Your income sits where old vs new regime can flip year to year. Recompute every April once you know your declared 80C/80D/HRA — pick whichever regime gives lower tax.",
		})
	}
	if req.Gross > 1500000 {
		out = append(out, suggestion{
			Title:       "Consider salary restructuring",
			Section:     "CTC",
			Potential:   round2(60000),
			Tag:         "high-impact",
			Description: "At 30% slab, restructuring CTC into LTA, meal cards, NPS employer contribution (80CCD(2) — up to 10% of basic, no cap in old regime), and reimbursements can shave significant tax. Talk to your payroll team.",
		})
	}
	out = append(out, suggestion{
		Title:       "Donate under 80G",
		Section:     "80G",
		Potential:   0,
		Tag:         "optional",
		Description: "Donations to approved charities are 50% or 100% deductible. Keep PAN-stamped receipts. Only available in the old regime.",
	})

	return out
}

func round2(v float64) float64 {
	return math.Round(v*100) / 100
}

func inr(v float64) string {
	return formatIndianNumber(int64(math.Round(v)))
}

func inrUpper(v float64) string {
	if math.IsInf(v, 1) {
		return "above"
	}
	return formatIndianNumber(int64(math.Round(v)))
}

func formatIndianNumber(n int64) string {
	if n < 0 {
		return "-" + formatIndianNumber(-n)
	}
	s := fmt.Sprintf("%d", n)
	if len(s) <= 3 {
		return s
	}
	last3 := s[len(s)-3:]
	rest := s[:len(s)-3]
	var groups []string
	for len(rest) > 2 {
		groups = append([]string{rest[len(rest)-2:]}, groups...)
		rest = rest[:len(rest)-2]
	}
	if len(rest) > 0 {
		groups = append([]string{rest}, groups...)
	}
	out := ""
	for i, g := range groups {
		if i > 0 {
			out += ","
		}
		out += g
	}
	return out + "," + last3
}
