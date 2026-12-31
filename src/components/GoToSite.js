import React, { useEffect } from "react";
import { useLocation } from "react-router-dom";

/** Sends the visitor to the same page on another Meksova address (app ↔ admin). */
export default function GoToSite({ origin, label }) {
  const location = useLocation();
  const target = `${origin}${location.pathname}${location.search}${location.hash}`;

  useEffect(() => {
    window.location.replace(target);
  }, [target]);

  return (
    <div style={{ minHeight: "60vh", display: "grid", placeItems: "center", padding: 24, textAlign: "center", color: "var(--text-2)" }}>
      <p>
        Taking you to {label}… <a href={target}>Continue</a>
      </p>
    </div>
  );
}
