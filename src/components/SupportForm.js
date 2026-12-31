import React, { useCallback, useEffect, useState } from "react";
import axios from "axios";
import { useTranslation } from "react-i18next";
import { apiUrl, ROUTES } from "config/api";
import "assets/css/support-form.css";

// "Send us a message" on the Help page. Messages land in the owner console's
// Support inbox; replies are emailed and also shown here.
export default function SupportForm() {
  const { t } = useTranslation();
  const [subject, setSubject] = useState("");
  const [text, setText] = useState("");
  const [busy, setBusy] = useState(false);
  const [flash, setFlash] = useState(null);
  const [mine, setMine] = useState(null);
  const [openId, setOpenId] = useState(null);

  const load = useCallback(() => {
    axios
      .get(apiUrl(`${ROUTES.ADMIN_DATA}/me/tickets`))
      .then((r) => setMine(r.data?.items || []))
      .catch(() => setMine(null));
  }, []);
  useEffect(load, [load]);

  const send = async (e) => {
    e.preventDefault();
    if (!subject.trim() || !text.trim()) return;
    setBusy(true);
    setFlash(null);
    try {
      await axios.post(apiUrl(`${ROUTES.ADMIN_DATA}/me/ticket`), { subject: subject.trim(), text: text.trim(), channel: window.Capacitor?.isNativePlatform?.() ? "app" : "web" });
      setSubject("");
      setText("");
      setFlash({ ok: true, text: t("help.form.sent", "Sent. We'll reply by email — you'll also see the answer here.") });
      load();
    } catch (err) {
      setFlash({ ok: false, text: err.response?.data?.message || t("help.form.failed", "Couldn't send that. Please try again, or email us.") });
    } finally {
      setBusy(false);
    }
  };

  const status = (s) => ({ open: t("help.form.stOpen", "Waiting for us"), pending: t("help.form.stPending", "Replied"), resolved: t("help.form.stResolved", "Resolved") })[s] || s;

  return (
    <div className="sf">
      <form className="sf-form" onSubmit={send}>
        <h4 className="sf-title">{t("help.form.title", "Send us a message")}</h4>
        <label className="sf-field">
          <span className="sf-label">{t("help.form.subject", "What's it about?")}</span>
          <input className="sf-input" value={subject} maxLength={150} onChange={(e) => setSubject(e.target.value)} required />
        </label>
        <label className="sf-field">
          <span className="sf-label">{t("help.form.message", "Your message")}</span>
          <textarea className="sf-input sf-textarea" value={text} maxLength={5000} rows={5} onChange={(e) => setText(e.target.value)} required />
        </label>
        <div className="sf-row">
          <button type="submit" className="sf-btn" disabled={busy || !subject.trim() || !text.trim()}>
            {busy ? t("help.form.sending", "Sending…") : t("help.form.send", "Send message")}
          </button>
          {flash && (
            <span className={`sf-flash${flash.ok ? " is-ok" : " is-bad"}`} role="status">
              {flash.text}
            </span>
          )}
        </div>
      </form>

      {mine && mine.length > 0 && (
        <div className="sf-mine">
          <h4 className="sf-title">{t("help.form.yours", "Your messages")}</h4>
          <ul className="sf-list">
            {mine.map((m) => {
              const open = openId === m.id;
              return (
                <li key={m.id} className="sf-item">
                  <button type="button" className="sf-item__head" aria-expanded={open} onClick={() => setOpenId(open ? null : m.id)}>
                    <span className="sf-item__subject">{m.subject}</span>
                    <span className={`sf-status sf-status--${m.status}`}>{status(m.status)}</span>
                  </button>
                  {open && (
                    <ol className="sf-thread">
                      {m.messages.map((x, i) => (
                        <li key={i} className={`sf-msg${x.from === "staff" ? " is-staff" : ""}`}>
                          <span className="sf-msg__who">{x.from === "staff" ? t("help.form.us", "Meksova support") : t("help.form.you", "You")} · {new Date(x.at).toLocaleString()}</span>
                          <span className="sf-msg__text">{x.text}</span>
                        </li>
                      ))}
                    </ol>
                  )}
                </li>
              );
            })}
          </ul>
        </div>
      )}
    </div>
  );
}
