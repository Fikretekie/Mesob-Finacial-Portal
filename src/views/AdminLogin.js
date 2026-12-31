import React, { useEffect, useRef, useState } from "react";
import { useNavigate } from "react-router-dom";
import { Helmet } from "react-helmet";
import { signIn, confirmSignIn, signOut, resetPassword, confirmResetPassword } from "aws-amplify/auth";
import getUserInfo from "utils/Getuser";
import { authHeader } from "utils/apiFetch";
import { clearAppStorageKeepingSession } from "utils/authStorage";
import { storePerms, STAFF_ROLE } from "utils/staffAccess";
import { appOrigin } from "utils/siteHosts";
import { apiUrl, ROUTES, CURRENT_ENV } from "../config/api";
import "../assets/css/admin-login.css";

const logo = "/transparent.png";

// Cognito's rules for this pool: 8+ characters with upper, lower, number, symbol.
const PASSWORD_RULE = /^(?=.*[a-z])(?=.*[A-Z])(?=.*\d)(?=.*[^A-Za-z0-9]).{8,}$/;

const CODE_STEPS = {
  CONFIRM_SIGN_IN_WITH_TOTP_CODE: "Enter the 6-digit code from your authenticator app.",
  CONFIRM_SIGN_IN_WITH_SMS_CODE: "Enter the code we texted you.",
  CONFIRM_SIGN_IN_WITH_EMAIL_CODE: "Enter the code we emailed you.",
};

/**
 * Sign-in for the owner console (admin.meksova.com): email + password only.
 * Handles the first-sign-in "choose a password" step (invited staff and
 * owner logins get a temporary password), forgotten passwords and sign-in
 * codes. Customer accounts are turned away.
 */
export default function AdminLogin() {
  const navigate = useNavigate();
  const [step, setStep] = useState("signin"); // signin | newPassword | code | forgot | reset
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [newPassword, setNewPassword] = useState("");
  const [code, setCode] = useState("");
  const [codeHint, setCodeHint] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState(null);
  const [info, setInfo] = useState(null);
  const firstField = useRef(null);

  useEffect(() => {
    firstField.current?.focus();
  }, [step]);

  const fail = (e, fallback) => setError(e?.message || fallback);

  // Signed in with Cognito: load the account and only let owners and staff in.
  const finish = async () => {
    const user = await getUserInfo();
    const res = await fetch(apiUrl(`${ROUTES.USERS}/${user?.userId}`), {
      headers: { "Content-Type": "application/json", Accept: "application/json", ...(await authHeader()) },
    });
    const data = await res.json().catch(() => ({}));
    const acct = data?.user;
    const role = Number(acct?.role);
    if (!res.ok || !acct || (role !== 0 && role !== STAFF_ROLE)) {
      await signOut();
      setError(null);
      setStep("signin");
      setInfo({ customer: true });
      return;
    }
    if (acct.disabled) {
      await signOut();
      setError("This account has been turned off. Ask the owner to turn it back on.");
      return;
    }
    clearAppStorageKeepingSession();
    localStorage.setItem("provider", "Email");
    localStorage.setItem("userId", user.userId);
    localStorage.setItem("user_email", acct.email || email);
    localStorage.setItem("user_name", acct.name || "");
    localStorage.setItem("role", String(role));
    storePerms(acct.staffPermissions);
    localStorage.setItem("authToken", "authenticated");
    navigate("/admin/console", { replace: true });
  };

  const handleNext = async (next) => {
    if (next.isSignedIn) return finish();
    const s = next.nextStep?.signInStep;
    if (s === "CONFIRM_SIGN_IN_WITH_NEW_PASSWORD_REQUIRED") {
      setStep("newPassword");
      return null;
    }
    if (CODE_STEPS[s]) {
      setCodeHint(CODE_STEPS[s]);
      setCode("");
      setStep("code");
      return null;
    }
    if (s === "RESET_PASSWORD") {
      setStep("forgot");
      setInfo({ text: "You need to set a new password first. We'll email you a code." });
      return null;
    }
    throw new Error(`Sign-in needs a step this page can't do yet (${s}). Contact support.`);
  };

  const run = (fn, fallback) => async (e) => {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      await fn();
    } catch (err) {
      console.error(`[admin sign-in] ${CURRENT_ENV}`, err?.name);
      fail(err, fallback);
    } finally {
      setBusy(false);
    }
  };

  const onSignIn = run(async () => {
    setInfo(null);
    await signOut();
    await handleNext(await signIn({ username: email.trim().toLowerCase(), password }));
  }, "Couldn't sign in. Check your email and password.");

  const onNewPassword = run(async () => {
    if (!PASSWORD_RULE.test(newPassword)) throw new Error("Use at least 8 characters with an upper-case letter, a lower-case letter, a number and a symbol.");
    await handleNext(await confirmSignIn({ challengeResponse: newPassword }));
  }, "Couldn't set your password.");

  const onCode = run(async () => {
    await handleNext(await confirmSignIn({ challengeResponse: code.trim() }));
  }, "That code didn't work.");

  const onForgot = run(async () => {
    await resetPassword({ username: email.trim().toLowerCase() });
    setInfo({ text: `We emailed a code to ${email.trim()}.` });
    setStep("reset");
  }, "Couldn't send a reset code.");

  const onReset = run(async () => {
    if (!PASSWORD_RULE.test(newPassword)) throw new Error("Use at least 8 characters with an upper-case letter, a lower-case letter, a number and a symbol.");
    await confirmResetPassword({ username: email.trim().toLowerCase(), confirmationCode: code.trim(), newPassword });
    setPassword("");
    setNewPassword("");
    setCode("");
    setStep("signin");
    setInfo({ text: "Password changed. Sign in with your new password." });
  }, "Couldn't change your password.");

  const titles = {
    signin: "Sign in",
    newPassword: "Choose your password",
    code: "Enter your code",
    forgot: "Reset your password",
    reset: "Set a new password",
  };

  return (
    <main className="al">
      <Helmet>
        <title>Meksova Admin</title>
      </Helmet>
      <section className="al__card" aria-labelledby="al-title">
        <div className="al__brand">
          <img src={logo} alt="" className="al__logo" />
          <span className="al__tag">Meksova Admin</span>
        </div>
        <h1 id="al-title" className="al__title">{titles[step]}</h1>

        {info?.customer && (
          <div className="al__note" role="status">
            This sign-in is for Meksova owners and staff. Customers sign in at{" "}
            <a href={`${appOrigin()}/login`}>{appOrigin().replace("https://", "")}</a>.
          </div>
        )}
        {info?.text && <div className="al__note" role="status">{info.text}</div>}
        {error && <div className="al__error" role="alert">{error}</div>}

        {step === "signin" && (
          <form onSubmit={onSignIn} className="al__form">
            <label className="al__field">
              <span>Email</span>
              <input ref={firstField} type="email" autoComplete="username" value={email} onChange={(e) => setEmail(e.target.value)} required />
            </label>
            <label className="al__field">
              <span>Password</span>
              <input type="password" autoComplete="current-password" value={password} onChange={(e) => setPassword(e.target.value)} required />
            </label>
            <button className="al__btn" type="submit" disabled={busy}>{busy ? "Signing in…" : "Sign in"}</button>
            <button type="button" className="al__link" onClick={() => { setError(null); setInfo(null); setStep("forgot"); }}>
              Forgot password?
            </button>
          </form>
        )}

        {step === "newPassword" && (
          <form onSubmit={onNewPassword} className="al__form">
            <p className="al__hint">This is your first sign-in. Choose a password only you know.</p>
            <label className="al__field">
              <span>New password</span>
              <input ref={firstField} type="password" autoComplete="new-password" value={newPassword} onChange={(e) => setNewPassword(e.target.value)} required />
            </label>
            <p className="al__hint">At least 8 characters, with upper- and lower-case letters, a number and a symbol.</p>
            <button className="al__btn" type="submit" disabled={busy}>{busy ? "Saving…" : "Save and sign in"}</button>
          </form>
        )}

        {step === "code" && (
          <form onSubmit={onCode} className="al__form">
            <p className="al__hint">{codeHint}</p>
            <label className="al__field">
              <span>Code</span>
              <input ref={firstField} inputMode="numeric" autoComplete="one-time-code" value={code} onChange={(e) => setCode(e.target.value)} required />
            </label>
            <button className="al__btn" type="submit" disabled={busy}>{busy ? "Checking…" : "Continue"}</button>
          </form>
        )}

        {step === "forgot" && (
          <form onSubmit={onForgot} className="al__form">
            <label className="al__field">
              <span>Email</span>
              <input ref={firstField} type="email" autoComplete="username" value={email} onChange={(e) => setEmail(e.target.value)} required />
            </label>
            <button className="al__btn" type="submit" disabled={busy}>{busy ? "Sending…" : "Email me a code"}</button>
            <button type="button" className="al__link" onClick={() => { setError(null); setInfo(null); setStep("signin"); }}>Back to sign in</button>
          </form>
        )}

        {step === "reset" && (
          <form onSubmit={onReset} className="al__form">
            <label className="al__field">
              <span>Code from the email</span>
              <input ref={firstField} inputMode="numeric" autoComplete="one-time-code" value={code} onChange={(e) => setCode(e.target.value)} required />
            </label>
            <label className="al__field">
              <span>New password</span>
              <input type="password" autoComplete="new-password" value={newPassword} onChange={(e) => setNewPassword(e.target.value)} required />
            </label>
            <p className="al__hint">At least 8 characters, with upper- and lower-case letters, a number and a symbol.</p>
            <button className="al__btn" type="submit" disabled={busy}>{busy ? "Saving…" : "Change password"}</button>
            <button type="button" className="al__link" onClick={() => { setError(null); setInfo(null); setStep("signin"); }}>Back to sign in</button>
          </form>
        )}
      </section>
    </main>
  );
}
