# Liste de naissance

Liste de naissance sans commission : les invités choisissent des cadeaux ou une participation libre, puis paient directement par Wero ou virement.

- `index.html` : page invités
- `admin.html` : espace parents (articles, dons déclarés, réglages)
- `config.js` : adresse et clé publique Supabase
- `supabase/schema.sql` : tables et fonctions. Les coordonnées bancaires ne sont renvoyées qu'avec le code d'accès invités.
- `supabase/functions/import-link` : lecture automatique d'une page produit (titre, image, prix)
