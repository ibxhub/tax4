package handlers

import (
	"math"
	"testing"
)

const eps = 0.5

func approxEqual(a, b float64) bool {
	return math.Abs(a-b) <= eps
}

func TestHRAExemption(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name                         string
		basic, hraReceived, rentPaid float64
		metro                        bool
		want                         float64
	}{
		{"metro: rent minus 10% basic is the binding leg",
			600000, 240000, 300000, true, 240000},
		{"non-metro: 40% of basic is the binding leg",
			500000, 300000, 400000, false, 200000},
		{"rent less than 10% basic: zero exempt",
			500000, 200000, 40000, true, 0},
		{"hra received is the binding leg",
			500000, 50000, 300000, true, 50000},
		{"no rent paid: zero exempt",
			500000, 200000, 0, true, 0},
		{"no hra received: zero exempt",
			500000, 0, 300000, true, 0},
	}
	for _, tc := range cases {
		tc := tc
		t.Run(tc.name, func(t *testing.T) {
			got := hraExemption(tc.basic, tc.hraReceived, tc.rentPaid, tc.metro)
			if !approxEqual(got, tc.want) {
				t.Fatalf("hraExemption=%.2f, want %.2f", got, tc.want)
			}
		})
	}
}

func TestNewRegime_RebateBoundary(t *testing.T) {
	t.Parallel()
	t.Run("income at rebate cap yields zero tax", func(t *testing.T) {
		// 7L taxable + 75k std ded = 7.75L gross still inside the rebate ceiling (taxable ≤7L).
		res := computeNewRegime(calcRequest{Gross: 775000})
		if !approxEqual(res.TaxableIncome, 700000) {
			t.Fatalf("taxable=%.2f, want 700000", res.TaxableIncome)
		}
		if !approxEqual(res.TotalTax, 0) {
			t.Fatalf("expected zero tax under 87A rebate, got %.2f", res.TotalTax)
		}
	})
	t.Run("just above rebate cap: full tax applies", func(t *testing.T) {
		res := computeNewRegime(calcRequest{Gross: 776000})
		// Taxable 701000. Slabs: 3-7L=5%=20000 + 7-7.01L=10%=100. Total 20100, +cess 804 = 20904.
		if !approxEqual(res.TotalTax, 20904) {
			t.Fatalf("totalTax=%.2f, want ~20904", res.TotalTax)
		}
	})
}

func TestNewRegime_SlabBreakdown(t *testing.T) {
	t.Parallel()
	// Gross 15L → taxable 14.25L.
	// Slabs: 0 + 5%*4L (20000) + 10%*3L (30000) + 15%*2L (30000) + 20%*2.25L (45000) = 125000. +4% cess = 130000.
	res := computeNewRegime(calcRequest{Gross: 1500000})
	if !approxEqual(res.TaxBeforeRebate, 125000) {
		t.Fatalf("taxBeforeRebate=%.2f, want 125000", res.TaxBeforeRebate)
	}
	if !approxEqual(res.TotalTax, 130000) {
		t.Fatalf("totalTax=%.2f, want 130000", res.TotalTax)
	}
}

func TestOldRegime_FullDeductions(t *testing.T) {
	t.Parallel()
	// Gross 15L, basic 6L, HRA 2.4L, rent 3L metro, 80C 1.5L, 80D 25k, NPS 50k.
	// HRA exempt = min(2.4L, 50% of 6L=3L, 3L - 0.6L = 2.4L) = 2.4L.
	// Std 50k + HRA 2.4L + 80C 1.5L + 80D 25k + NPS 50k = 5.15L deductions.
	// Taxable = 15L - 5.15L = 9.85L.
	// Old slabs: 5% of 2.5L (12500) + 20% of 4.85L (97000) = 109500. +4% cess = 113880.
	hra := hraExemption(600000, 240000, 300000, true)
	res := computeOldRegime(calcRequest{
		Gross: 1500000, BasicSalary: 600000,
		HRAReceived: 240000, RentPaid: 300000, Metro: true,
		Sec80C: 150000, Sec80D: 25000, Sec80CCD1B: 50000,
	}, hra)
	if !approxEqual(res.TotalDeductions, 515000) {
		t.Fatalf("totalDeductions=%.2f, want 515000", res.TotalDeductions)
	}
	if !approxEqual(res.TaxableIncome, 985000) {
		t.Fatalf("taxableIncome=%.2f, want 985000", res.TaxableIncome)
	}
	if !approxEqual(res.TotalTax, 113880) {
		t.Fatalf("totalTax=%.2f, want 113880", res.TotalTax)
	}
}

func TestOldRegime_RebateBoundary(t *testing.T) {
	t.Parallel()
	t.Run("taxable 5L: full 12500 rebate -> zero tax", func(t *testing.T) {
		res := computeOldRegime(calcRequest{Gross: 550000}, 0) // std ded 50k -> taxable 5L
		if !approxEqual(res.TaxableIncome, 500000) {
			t.Fatalf("taxable=%.2f, want 500000", res.TaxableIncome)
		}
		if !approxEqual(res.TotalTax, 0) {
			t.Fatalf("expected zero tax at the rebate boundary, got %.2f", res.TotalTax)
		}
	})
	t.Run("taxable just above 5L: rebate vanishes", func(t *testing.T) {
		res := computeOldRegime(calcRequest{Gross: 551000}, 0) // taxable 501000
		// 12500 + 200 = 12700, +4% cess 508 = 13208.
		if !approxEqual(res.TotalTax, 13208) {
			t.Fatalf("totalTax=%.2f, want ~13208", res.TotalTax)
		}
	})
}

func TestOldRegime_SeniorSlabs(t *testing.T) {
	t.Parallel()
	// Senior: 0–3L free. Gross 7L, no deductions other than 50k std -> taxable 6.5L.
	// Slabs: 5% of (5L-3L)=2L -> 10000, 20% of (6.5L-5L)=1.5L -> 30000. Total 40000.
	// Taxable >5L so no rebate. +4% cess 1600 = 41600.
	res := computeOldRegime(calcRequest{Gross: 700000, AgeBand: "senior"}, 0)
	if !approxEqual(res.TotalTax, 41600) {
		t.Fatalf("senior totalTax=%.2f, want 41600", res.TotalTax)
	}
}

func TestOldRegime_SuperSeniorSlabs(t *testing.T) {
	t.Parallel()
	// Super senior: 0–5L free. Gross 12L, only std ded 50k -> taxable 11.5L.
	// Slabs: 20% of (10L-5L)=5L -> 100000, 30% of (11.5L-10L)=1.5L -> 45000. Total 145000.
	// +4% cess 5800 = 150800.
	res := computeOldRegime(calcRequest{Gross: 1200000, AgeBand: "supersenior"}, 0)
	if !approxEqual(res.TotalTax, 150800) {
		t.Fatalf("super-senior totalTax=%.2f, want 150800", res.TotalTax)
	}
}

func TestApplySlabs_StopsAtTaxable(t *testing.T) {
	t.Parallel()
	slabs := []slab{
		{0, 300000, 0},
		{300000, 700000, 0.05},
		{700000, math.Inf(1), 0.10},
	}
	tax, br := applySlabs(500000, slabs)
	// Only the second slab is partially touched: 5% of 2L = 10000.
	if !approxEqual(tax, 10000) {
		t.Fatalf("tax=%.2f, want 10000", tax)
	}
	if len(br) != 2 {
		t.Fatalf("expected breakdown of 2 entries (incl zero-rate), got %d", len(br))
	}
}

func TestFormatIndianNumber(t *testing.T) {
	t.Parallel()
	cases := []struct {
		in   int64
		want string
	}{
		{0, "0"},
		{999, "999"},
		{1000, "1,000"},
		{100000, "1,00,000"},
		{1500000, "15,00,000"},
		{12345678, "1,23,45,678"},
		{-1500000, "-15,00,000"},
	}
	for _, tc := range cases {
		if got := formatIndianNumber(tc.in); got != tc.want {
			t.Errorf("formatIndianNumber(%d)=%q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestSuggestions_GapsDrivenByInput(t *testing.T) {
	t.Parallel()
	t.Run("maxed 80C/80D/NPS suppresses those tips", func(t *testing.T) {
		sugg := buildSuggestions(calcRequest{
			Gross:      1500000,
			Sec80C:     150000,
			Sec80D:     25000,
			Sec80CCD1B: 50000,
		}, 0)
		for _, s := range sugg {
			if s.Section == "80C" || s.Section == "80D" || s.Section == "80CCD(1B)" {
				t.Fatalf("did not expect suggestion for %s when maxed; got %q", s.Section, s.Title)
			}
		}
	})
	t.Run("zero 80C surfaces the 80C tip", func(t *testing.T) {
		sugg := buildSuggestions(calcRequest{Gross: 1000000}, 0)
		found := false
		for _, s := range sugg {
			if s.Section == "80C" {
				found = true
				break
			}
		}
		if !found {
			t.Fatal("expected 80C suggestion when Sec80C is zero")
		}
	})
}
