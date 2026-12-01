# Lull: business and launch context (from the claude.ai chat)

This is the non-code background, so Claude Code can carry the whole project. Read HANDOFF.md for the code.

## Who and how
- Liam Winckel builds and markets Lull. He publishes under an individual Apple Developer account (Team TMXB3PHSKJ, "LIAM RYAN WINCKEL").
- How he likes to work:
  - Smooth, organic, zen; no jerks.
  - Push to main.
  - Give one command when he needs to run something.
  - He tests on his iPhone.
  - Behind-the-build content shows hands and screen only.
- Website work (app.liamwinckel.com, repo `apps`) happens in a separate thread. Don't change it from here.

## App Store Connect
- App ID 6841068147, bundle com.liamwinckel.lull.
- **1.0 (build 1) is submitted and in review, set to manual release.**
  - Submitted alongside: the yearly subscription, lifetime purchase and subscription group.
  - Not on sale in China mainland. Available in 174 regions.
  - Free download, "Data Not Collected", age rating 9+.
  - Categories: Health & Fitness / Lifestyle. Subtitle: "Touch it, breathe, drift off".
- Products:
  - `com.liamwinckel.lull.premium.yearly`
  - `com.liamwinckel.lull.premium.lifetime`
  - `com.liamwinckel.lull.premium.monthly`: built into the 1.1 code; **not yet created in App Store Connect**.
- **Pricing agreed for 1.1:**
  - Monthly $3.99, no trial.
  - Yearly $19.99 with a 7-day free trial.
  - Lifetime $29.99 at launch, raised to $49.99 after 2–4 weeks.
- **To do after 1.0 is approved:**
  1. Release it.
  2. Create the monthly product.
  3. Set the yearly price to $19.99 when 1.1 ships.
  4. Create the LAVA100 offer code.
  5. Make the description price-free: "Choose yearly (with a 7-day free trial for new subscribers), monthly, or a one-time lifetime unlock."
  6. Submit 1.1: Metal lamp, premium previews, Lock Screen and Live Wallpaper features.
- Apple Small Business Program: Apple takes 15%, so yearly $19.99 nets about $16.99.

## Free vs Premium (1.1)
- **Free:**
  - Looks: classic, ocean, sunset, midnight, forest.
  - Lamps: classic, rocket, globe.
  - Core lamp, sounds and breathing.
- **Premium:**
  - 60+ looks.
  - Design lab: the metal, transparency, drift and glow sliders.
  - Saved presets, live widgets, Lock Screen lava and live wallpapers.
- Non-subscribers can try any premium look or lamp for 10 seconds, then see the paywall. The paywall shows on first launch and again on the third day of use.

## Marketing
- **Budget:** $200 a month. Plan: Apple Ads at about $5/day plus Reels boosts at $2–3/day first. Add Meta in months 2–3; Meta playable ads need an SDK/MMP, which would change the privacy label.
- **Playbook doc** (strategy, 8 ad concepts, playable spec, Instagram setup, a 30-post bank, first 30 days): https://claude.ai/artifact/FSA6zVYCDUwP9FdVEGbSuJ
- **Instagram graphics:** 84 JPGs in `~/Downloads/lull-instagram-graphics`: singles, carousels, stories and reel covers.
- **Playable ad:**
  - Interactive lava with wax/liquid/light/finish/amount/particles/glow controls.
  - Preview: https://claude.ai/artifact/VzFeUzVZMtL9CE3vDPpeSS
  - Packages for Meta, AppLovin, Google and TikTok came as `lull-playable-ads.zip`.
- **Ads accounts:** setting up Meta Business / Apple Ads was started in the browser but stopped at sign-in.
  - Never enter card details or accept terms for Liam; he does those himself.
- **App Store screenshots:** 6.3" set, 1206×2622, one look and tinted background per slide. They're on the `asc-assets` branch.

## Profit estimates given (rough)
- With ads plus the $99 developer fee, break-even is about 200 paying subscribers. Without ads it's about 8.
- Revenue scales with conversion. Organic Reels and Apple Ads are the cheapest growth to start.
