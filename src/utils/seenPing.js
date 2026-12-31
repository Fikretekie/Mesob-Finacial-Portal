import axios from "axios";
import { apiUrl, ROUTES } from "config/api";

const KEY = "mksv_seen_at";
const EVERY = 6 * 3600000;

/** Tells the owner console "this customer used Meksova today" (powers Usage). */
export function pingSeen() {
  try {
    if (!localStorage.getItem("authToken")) return;
    const last = Number(localStorage.getItem(KEY) || 0);
    if (Date.now() - last < EVERY) return;
    localStorage.setItem(KEY, String(Date.now()));
    const platform = window.Capacitor?.isNativePlatform?.() ? "app" : "web";
    axios.post(apiUrl(`${ROUTES.ADMIN_DATA}/me/seen`), { platform }).catch(() => localStorage.removeItem(KEY));
  } catch (e) {
    // Usage stats are best-effort; never get in the customer's way.
  }
}
