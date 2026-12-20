// Edge function "import-link" : lit la page d'un produit et renvoie titre, image, description, prix.
// Réservée à l'admin : vérifie le mot de passe admin via la fonction SQL admin_login.

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

function decode(s: string) {
  return s
    .replace(/&amp;/g, "&").replace(/&quot;/g, '"').replace(/&#39;|&apos;/g, "'")
    .replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&nbsp;/g, " ")
    .replace(/&#(\d+);/g, (_, n) => String.fromCharCode(+n))
    .replace(/&#x([0-9a-f]+);/gi, (_, n) => String.fromCharCode(parseInt(n, 16)))
    .trim();
}

function meta(html: string, names: string[]) {
  for (const n of names) {
    const re1 = new RegExp(`<meta[^>]+(?:property|name|itemprop)=["']${n}["'][^>]*content=["']([^"']*)["']`, "i");
    const re2 = new RegExp(`<meta[^>]+content=["']([^"']*)["'][^>]*(?:property|name|itemprop)=["']${n}["']`, "i");
    const m = html.match(re1) || html.match(re2);
    if (m && m[1].trim()) return decode(m[1]);
  }
  return null;
}

function toCents(v: unknown): number | null {
  if (v == null) return null;
  let s = String(v).replace(/[^\d.,]/g, "");
  if (!s) return null;
  if (s.includes(",") && s.includes(".")) s = s.lastIndexOf(",") > s.lastIndexOf(".") ? s.replace(/\./g, "").replace(",", ".") : s.replace(/,/g, "");
  else s = s.replace(",", ".");
  const n = parseFloat(s);
  return isFinite(n) && n > 0 ? Math.round(n * 100) : null;
}

function findProduct(node: any): any {
  if (!node || typeof node !== "object") return null;
  if (Array.isArray(node)) { for (const n of node) { const r = findProduct(n); if (r) return r; } return null; }
  const t = node["@type"];
  if (t === "Product" || (Array.isArray(t) && t.includes("Product")) || t === "ProductGroup") return node;
  for (const k of ["@graph", "mainEntity", "itemListElement"]) { const r = findProduct(node[k]); if (r) return r; }
  return null;
}

function fromJsonLd(html: string) {
  const out: any = {};
  for (const m of html.matchAll(/<script[^>]+application\/ld\+json[^>]*>([\s\S]*?)<\/script>/gi)) {
    try {
      const p = findProduct(JSON.parse(m[1].trim()));
      if (!p) continue;
      out.title ??= p.name;
      out.description ??= p.description;
      const img = Array.isArray(p.image) ? p.image[0] : p.image;
      out.image_url ??= typeof img === "string" ? img : img?.url;
      out.brand ??= typeof p.brand === "string" ? p.brand : p.brand?.name;
      let offers = p.offers ?? p.hasVariant?.[0]?.offers;
      if (Array.isArray(offers)) offers = offers[0];
      out.price_cents ??= toCents(offers?.price ?? offers?.lowPrice ?? offers?.priceSpecification?.price);
    } catch { /* JSON invalide : on ignore */ }
  }
  return out;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const { pw, url } = await req.json();
    const base = Deno.env.get("SUPABASE_URL")!;
    const key = Deno.env.get("SUPABASE_ANON_KEY")!;
    const ok = await fetch(`${base}/rest/v1/rpc/admin_login`, {
      method: "POST",
      headers: { apikey: key, Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify({ p_pw: pw }),
    }).then((r) => r.json()).catch(() => false);
    if (ok !== true) return json({ error: "mot_de_passe_invalide" }, 401);

    const u = new URL(url);
    if (!/^https?:$/.test(u.protocol)) return json({ error: "lien_invalide" }, 400);

    const res = await fetch(u, {
      redirect: "follow",
      headers: {
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36",
        "Accept": "text/html,application/xhtml+xml",
        "Accept-Language": "fr-FR,fr;q=0.9",
      },
      signal: AbortSignal.timeout(12000),
    });
    const html = (await res.text()).slice(0, 3_000_000);
    if (!res.ok || /<title[^>]*>\s*(just a moment|access denied|attention required|pardon our interruption)/i.test(html)) {
      return json({ error: "site_bloque" });
    }
    const ld = fromJsonLd(html);
    const titleTag = html.match(/<title[^>]*>([^<]*)<\/title>/i)?.[1];

    let image = ld.image_url ?? meta(html, ["og:image", "og:image:secure_url", "twitter:image", "image"]);
    if (image) { try { image = new URL(decode(image), res.url).href; } catch { image = null; } }

    const result = {
      title: ld.title ?? meta(html, ["og:title", "twitter:title"]) ?? (titleTag ? decode(titleTag) : null),
      brand: ld.brand ?? meta(html, ["og:site_name", "product:brand"]) ?? u.hostname.replace(/^www\./, ""),
      description: ld.description ?? meta(html, ["og:description", "description", "twitter:description"]),
      image_url: image,
      price_cents: ld.price_cents ?? toCents(meta(html, ["product:price:amount", "og:price:amount", "price", "twitter:data1"])),
      url: res.url || url,
      blocked: !res.ok,
    };
    if (result.description && result.description.length > 400) result.description = result.description.slice(0, 397) + "…";
    return json(result);
  } catch (e) {
    return json({ error: "lecture_impossible", detail: String(e).slice(0, 200) }, 200);
  }
});
