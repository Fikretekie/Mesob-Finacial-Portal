import { getEnv } from "config/api";

// The owner/staff console lives on its own address (admin.meksova.com, or
// admin-staging.meksova.com for staging); customers use app.meksova.com.
// Both addresses serve the same build: these helpers decide which side of
// the app a page belongs on and where to send people who land on the other.

const ADMIN_ORIGIN = { production: "https://admin.meksova.com", staging: "https://admin-staging.meksova.com" };
const APP_ORIGIN = { production: "https://app.meksova.com", staging: "https://staging.meksova.com" };

const host = () => (typeof window === "undefined" ? "" : window.location.hostname);

export const isLocalHost = () => /^(localhost|127\.0\.0\.1|\[::1\])$/.test(host());
export const isAdminHost = () => /^admin(-staging)?\.meksova\.com$/.test(host());

export const adminOrigin = () => ADMIN_ORIGIN[getEnv()] || ADMIN_ORIGIN.staging;
export const appOrigin = () => APP_ORIGIN[getEnv()] || APP_ORIGIN.staging;

/** On the customer address the console isn't served: it moved to the admin address. */
export const consoleLivesElsewhere = () => !isLocalHost() && !isAdminHost();
/** On the admin address, customer pages (dashboard, sign-up, plans) live on the app address. */
export const customerLivesElsewhere = () => isAdminHost();
