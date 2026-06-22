(function () {
  const STORAGE_KEY = "fullstack1.jwt";

  hydrateJWT();
  if (!localStorage.getItem(STORAGE_KEY)) {
    window.location.href = "/auth/login";
    return;
  }

  const form = document.getElementById("tax-form");
  if (!form) return;

  const empty = document.getElementById("result-empty");
  const body = document.getElementById("result-body");
  const suggSection = document.getElementById("suggestions");
  const suggGrid = document.getElementById("sugg-grid");
  const submitBtn = form.querySelector('button[type="submit"]');

  const fmt = (n) => "₹" + Math.round(n).toLocaleString("en-IN");

  form.addEventListener("submit", async (e) => {
    e.preventDefault();
    const data = readForm();
    if (data.gross <= 0) return;

    setLoading(true);
    try {
      const res = await fetch("/api/calculate", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Bearer " + localStorage.getItem(STORAGE_KEY),
        },
        body: JSON.stringify(data),
      });
      if (res.status === 401) {
        localStorage.removeItem(STORAGE_KEY);
        window.location.href = "/auth/login";
        return;
      }
      if (!res.ok) throw new Error(await res.text());
      const out = await res.json();
      render(out);
    } catch (err) {
      console.error(err);
      showError("Could not calculate tax: " + err.message);
    } finally {
      setLoading(false);
    }
  });

  form.addEventListener("reset", () => {
    empty.classList.remove("hidden");
    body.classList.add("hidden");
    suggSection.classList.add("hidden");
    clearError();
  });

  function hydrateJWT() {
    const params = new URLSearchParams(window.location.search);
    const jwt = params.get("jwt");
    if (jwt) {
      localStorage.setItem(STORAGE_KEY, jwt);
      params.delete("jwt");
      const cleaned =
        window.location.pathname +
        (params.toString() ? "?" + params.toString() : "") +
        window.location.hash;
      window.history.replaceState({}, "", cleaned);
    }
  }

  function setLoading(on) {
    submitBtn.disabled = on;
    submitBtn.textContent = on ? "Calculating…" : "Calculate tax";
    submitBtn.classList.toggle("is-loading", on);
  }

  function showError(msg) {
    const el = document.getElementById("form-error");
    if (!el) return;
    el.textContent = msg;
    el.classList.remove("hidden");
  }

  function clearError() {
    const el = document.getElementById("form-error");
    if (!el) return;
    el.textContent = "";
    el.classList.add("hidden");
  }

  function readForm() {
    const num = (id) => parseFloat(document.getElementById(id).value || "0");
    return {
      gross: num("gross"),
      basicSalary: num("basicSalary"),
      hraReceived: num("hraReceived"),
      rentPaid: num("rentPaid"),
      metro: document.getElementById("metro").checked,
      sec80c: num("sec80c"),
      sec80d: num("sec80d"),
      sec80ccd1b: num("sec80ccd1b"),
      homeLoanInt: num("homeLoanInt"),
      otherDed: num("otherDed"),
      ageBand: document.getElementById("ageBand").value,
    };
  }

  function render(out) {
    clearError();
    empty.classList.add("hidden");
    body.classList.remove("hidden");

    const oldCard = document.getElementById("card-old");
    const newCard = document.getElementById("card-new");
    const oldPill = document.getElementById("pill-old");
    const newPill = document.getElementById("pill-new");

    oldCard.classList.toggle("is-best", out.recommended === "old");
    newCard.classList.toggle("is-best", out.recommended === "new");
    oldPill.textContent = out.recommended === "old" ? "Lower tax" : "";
    newPill.textContent = out.recommended === "new" ? "Lower tax" : "";

    document.getElementById("old-deductions").textContent = fmt(out.old.totalDeductions);
    document.getElementById("old-taxable").textContent = fmt(out.old.taxableIncome);
    document.getElementById("old-tax").textContent = fmt(out.old.totalTax);
    document.getElementById("old-take").textContent = fmt(out.old.takeHome);

    document.getElementById("new-deductions").textContent = fmt(out.new.totalDeductions);
    document.getElementById("new-taxable").textContent = fmt(out.new.taxableIncome);
    document.getElementById("new-tax").textContent = fmt(out.new.totalTax);
    document.getElementById("new-take").textContent = fmt(out.new.takeHome);

    const recoTitle = document.getElementById("reco-title");
    const recoSub = document.getElementById("reco-sub");
    const regimeName = out.recommended === "old" ? "Old Regime" : "New Regime";
    if (out.savings > 0) {
      recoTitle.textContent = `Pick the ${regimeName}`;
      recoSub.textContent = `Saves you ${fmt(out.savings)} compared to the other regime.`;
    } else {
      recoTitle.textContent = "Either regime works";
      recoSub.textContent = "Both regimes yield the same tax for your numbers.";
    }

    renderSuggestions(out.suggestions || []);
  }

  function renderSuggestions(items) {
    suggGrid.innerHTML = "";
    if (!items.length) {
      suggSection.classList.add("hidden");
      return;
    }
    suggSection.classList.remove("hidden");

    for (const s of items) {
      const card = document.createElement("div");
      card.className = "sugg-card tag-" + s.tag;

      const head = document.createElement("div");
      head.className = "sugg-head";
      const title = document.createElement("div");
      title.className = "sugg-title";
      title.textContent = s.title;
      const sec = document.createElement("span");
      sec.className = "sugg-section";
      sec.textContent = s.section;
      head.appendChild(title);
      head.appendChild(sec);

      const desc = document.createElement("p");
      desc.className = "sugg-desc";
      desc.textContent = s.description;

      const pot = document.createElement("div");
      pot.className = "sugg-potential" + (s.potential > 0 ? "" : " zero");
      pot.textContent =
        s.potential > 0
          ? `Indicative tax saved: ${fmt(s.potential)}`
          : "General guidance";

      card.appendChild(head);
      card.appendChild(desc);
      card.appendChild(pot);
      suggGrid.appendChild(card);
    }
  }
})();
