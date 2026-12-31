import React, { useState } from "react";
import axios from "axios";
import { apiUrl, ROUTES } from "config/api";
import "assets/css/support-form.css";

// "Have a promo code?" on the Subscription page. The owner console creates the
// codes as Stripe coupons; this applies one to the customer's subscription
// (or holds it until they subscribe).
export default function PromoCodeBox() {
  const [open, setOpen] = useState(false);
  const [code, setCode] = useState("");
  const [busy, setBusy] = useState(false);
  const [flash, setFlash] = useState(null);

  const apply = async (e) => {
    e.preventDefault();
    setBusy(true);
    setFlash(null);
    try {
      const r = await axios.post(apiUrl(`${ROUTES.ADMIN_DATA}/me/promo`), { code: code.trim() });
      setFlash({ ok: true, text: r.data?.message || "Code applied." });
      setCode("");
    } catch (err) {
      setFlash({ ok: false, text: err.response?.data?.message || "Couldn't apply that code. Please try again." });
    } finally {
      setBusy(false);
    }
  };

  if (!open) {
    return (
      <button type="button" className="sf-link" onClick={() => setOpen(true)}>
        Have a promo code?
      </button>
    );
  }
  return (
    <form className="sf-form sf-promo" onSubmit={apply}>
      <label className="sf-field">
        <span className="sf-label">Promo code</span>
        <input className="sf-input mono" value={code} maxLength={20} autoCapitalize="characters" onChange={(e) => setCode(e.target.value.toUpperCase().replace(/[^A-Z0-9]/g, ""))} />
      </label>
      <div className="sf-row">
        <button type="submit" className="sf-btn" disabled={busy || code.length < 4}>
          {busy ? "Applying…" : "Apply code"}
        </button>
        {flash && (
          <span className={`sf-flash${flash.ok ? " is-ok" : " is-bad"}`} role="status">
            {flash.text}
          </span>
        )}
      </div>
    </form>
  );
}
