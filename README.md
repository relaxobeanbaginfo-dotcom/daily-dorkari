# Daily Dorkari store

Online store for the Facebook page Daily Dorkari (facebook.com/ChocolicaBangladesh).
Built on the Relaxo store engine: plain HTML, CSS and JavaScript, no build step.

## Try it on a computer
Open a terminal in this folder, run `python -m http.server 8080`, then open http://localhost:8080

## Live setup
- Site: https://dailydorkari.com (Cloudflare Pages project `daily-dorkari`, built from the `live` branch)
- Database: Supabase project "Daily Dorkari" (Singapore). Separate from every other store.
- `functions/db`: passes database requests through dailydorkari.com/db, because some internet providers
  cannot reach supabase.co. `_routes.json` keeps every other page free of function use.
- Admin: https://dailydorkari.com/#/admin. Only emails on the staff list can create a password.
- Rebuild from zero: run `supabase/all.sql`, then `supabase/seed.sql`, then add the owner to `public.staff`.

## Files
- `data.js`: starting catalogue (55 products, 6 categories)
- `products/`: photos. `name.jpg` is the clean photo, `name-2.jpg` is the original poster
- `banners/`: home page banners
- `app.js`: store, `admin.js` and `admin-growth.js`: admin
- `styles.css`: the Daily Dorkari theme is the last block
