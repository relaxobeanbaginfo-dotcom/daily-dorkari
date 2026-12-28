# Daily Dorkari store

Online store for the Facebook page Daily Dorkari (facebook.com/ChocolicaBangladesh).
Built on the Relaxo store engine: plain HTML, CSS and JavaScript, no build step.

## Try it on a computer
Open a terminal in this folder, run `python -m http.server 8080`, then open http://localhost:8080

## Preview mode
`supabase-config.js` is empty, so the store runs without a database. Orders and admin changes stay in the
browser that made them, and a yellow bar says so. The admin opens without a password in this mode.

## Going live
1. Make a NEW Supabase project for Daily Dorkari. Never reuse the Relaxo project.
2. In `supabase/setup.sql`, replace `OWNER_EMAIL@example.com` with the owner's email.
3. In the SQL Editor, run in this order: setup, v2_accounts_alerts, v3_staff_lock, v4_phone_accounts_telegram,
   v5_customer_profile, v6_growth, v7_security.
4. Paste the project URL and publishable key into `supabase-config.js`. The preview bar disappears.
5. Put this folder in a new GitHub repo and connect it to Cloudflare Pages.
6. In Supabase > Authentication > URL Configuration, set the Site URL to the live address.
7. Open `/#/admin`, create the owner login and save the settings once.
8. Place one test order and check that it shows in the admin.

## Owner must confirm before launch
- Stock: every product or option starts at 20
- Delivery charge: Tk 60 inside Dhaka, Tk 120 outside
- Return window (1 day) and the policy pages, which are carried over from the engine
- bKash, Nagad or Rocket number: none is set, so only cash on delivery shows

## Files
- `data.js`: starting catalogue (55 products, 6 categories)
- `products/`: photos. `name.jpg` is the clean photo, `name-2.jpg` is the original poster
- `banners/`: home page banners
- `app.js`: store, `admin.js` and `admin-growth.js`: admin
- `styles.css`: the Daily Dorkari theme is the last block
