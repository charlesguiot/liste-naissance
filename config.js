// Connexion à la base Supabase (clé publique : elle peut être visible, les données sensibles sont protégées côté serveur)
window.LISTE_CONFIG = {
  supabaseUrl: "https://ifrrcjcbfzbeyevnkinq.supabase.co",
  supabaseKey: "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImlmcnJjamNiZnpiZXlldm5raW5xIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTc3NTgzNTIsImV4cCI6MjExMzMzNDM1Mn0.5pRM9K6wPNl26fW4WbYwdfSpIKEt05QpRwxMNk49TJA",
  parents: "Charles & Salomé",
  dueDate: "2027-04-05",
};

window.api = async function (fn, args = {}) {
  const c = window.LISTE_CONFIG;
  const r = await fetch(`${c.supabaseUrl}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { apikey: c.supabaseKey, Authorization: `Bearer ${c.supabaseKey}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const t = await r.text();
  const d = t ? JSON.parse(t) : null;
  if (!r.ok) throw new Error((d && d.message) || "erreur");
  return d;
};

window.esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
window.euros = (c) => (c / 100).toLocaleString("fr-FR", { style: "currency", currency: "EUR", minimumFractionDigits: c % 100 ? 2 : 0 });
window.safeUrl = (u) => (/^https:\/\//i.test(u || "") ? u : "");
