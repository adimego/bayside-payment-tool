# Bayside Payment Tool

Out-the-door quotes and monthly payment estimates on in-stock vehicles at
**Bayside Chrysler Dodge Jeep Ram**, King George, VA · (540) 775-2277.

Live site: https://adimego.github.io/bayside-payment-tool/

Mobile-first and static (plain HTML, CSS and JavaScript modules, no build step), hosted on GitHub Pages.
Pages serves the `gh-pages` branch. Work goes to `main`, and the GitHub Actions workflow copies `main` to `gh-pages` after the tests pass, so only tested code goes live.
This is **phase 1 plus staff accounts**. It covers the quote math, inventory search, vehicle quote pages, similar vehicles, a rule-based
"find by monthly payment" tool (all running on the sample vAuto report), and staff login with saved, shareable quotes on Supabase. A daily job imports the vAuto AI Inventory Feed from email; AI suggestions come in a later phase (see below).

## Quote rules

| Step | Rule |
| --- | --- |
| Start | vAuto price. New-vehicle prices in the feed already have manufacturer rebates taken off. Used vehicles follow the same rules. |
| Total Selling Price (TSP) | vAuto price + **$995** processing fee (the feed leaves it out) |
| Tax | **4.25%** of the full TSP for a Virginia ZIP or a blank ZIP, with no trade-in tax credit. For a non-Virginia ZIP, the tool uses that state's **motor-vehicle** tax rate when it differs from general retail sales tax (for example Maryland's 6.5% titling excise tax, North Carolina's 3% highway use tax), **plus Virginia's 0.10% local business tax**. The breakdown shows the split, for example **Tax (MD 6.60%: MD 6.50% + VA business 0.10%)**. In states that add local tax to a vehicle purchase, the out-of-state portion is the combined state + local rate by ZIP when on file (NYC is 8.875%, so the quote is 8.975%). If no ZIP-level rate is on file, it uses the state rate plus 0.10% and labels it "state rate only; local tax may apply." Modeled caps (such as South Carolina's $500 infrastructure maintenance fee cap) apply only to the out-of-state portion after any trade-in credit; the 0.10% VA business tax is added on the **full** TSP, uncapped, because Virginia itself does not allow a trade-in credit. In states that tax only the price minus the trade-in, tax on the out-of-state portion is **rate × max(0, TSP − trade value)**; the trade **value** is used, not equity, and the loan payoff does not change the tax. The breakdown then shows **Taxable amount $X (trade credit applied)**. Virginia, California, Hawaii, and D.C. tax the full TSP. Michigan caps the credit at **$12,000** in 2026. Oklahoma splits the rate (3.25% excise on the full price, 1.25% sales tax on the difference). A manual tax-percent override replaces the **total** rate (it is not increased by 0.10%) and is applied to the same taxable base the state rule would use. Virginia quotes stay at **4.25%**, which already includes the business tax, with no trade-in credit. |
| Registration | **$153.50** for Virginia or a blank ZIP; **$753.50** for any out-of-state ZIP |
| Military / First Responder | optional **−$500** on **new** vehicles only, applied **after** tax. Used vehicles are not eligible. |
| Out-the-door (OTD) | TSP + tax + registration − $500 (if a new vehicle and the rebate is picked) |
| Trade equity | trade value − loan payoff. Positive equity comes off and negative equity is added. |
| Amount financed | OTD − down payment − trade equity, never below $0 |
| Payment | standard amortization: `P = A·r / (1 − (1 + r)^−n)`, where r = APR/12 |

**APR by credit tier.** The table below is the 36-month rate for **used / pre-owned** vehicles, plus 0.5% for every extra 12 months. **New** vehicles are 0.5 percentage points lower at every term (9.0% Good at 36 months, 10.5% at 72 months, and so on). The rate reference is the `TIERS` table in `src/quote.js`. The APR is used to calculate the monthly payment but is hidden from customer-facing views; signed-in approved staff see a small "Staff: APR x.xx%" note on the vehicle quote page.

Used / pre-owned:

| Credit | 36 | 48 | 60 | 72 | 84 |
| --- | --- | --- | --- | --- | --- |
| Poor | 19.5% | 20.0% | 20.5% | 21.0% | 21.5% |
| Fair | 15.5% | 16.0% | 16.5% | 17.0% | 17.5% |
| Good | 9.5% | 10.0% | 10.5% | 11.0% | 11.5% |
| Great | 7.5% | 8.0% | 8.5% | 9.0% | 9.5% |
| Excellent | 5.5% | 6.0% | 6.5% | 7.0% | 7.5% |

New:

| Credit | 36 | 48 | 60 | 72 | 84 |
| --- | --- | --- | --- | --- | --- |
| Poor | 19.0% | 19.5% | 20.0% | 20.5% | 21.0% |
| Fair | 15.0% | 15.5% | 16.0% | 16.5% | 17.0% |
| Good | 9.0% | 9.5% | 10.0% | 10.5% | 11.0% |
| Great | 7.0% | 7.5% | 8.0% | 8.5% | 9.0% |
| Excellent | 5.0% | 5.5% | 6.0% | 6.5% | 7.0% |

**Term caps by vehicle age.** Age is the current model year minus the vehicle's model year (the year at the start of the Vehicle string). The current model year is the constant `CURRENT_MODEL_YEAR = 2026` in `src/quote.js`, not derived from the calendar (a September model-year rollover would already be 2027 in November 2026 and would shift these boundaries).

| Model year | Age in 2026 | Max term |
| --- | --- | --- |
| 2021 and newer | 5 or less | 84 months (no cap) |
| 2017–2020 | 6 to 9 | 72 months |
| 2016 and older | 10 or more | 60 months |

If the selected term is longer than the cap, the tool auto-selects the maximum and disables the longer term buttons, with a short note such as "Max term for 2016 and older: 60 months." Inventory card estimates and Find by payment use each vehicle's own cap and new/used rate.

**Worked example**, checked by hand and covered in `tests/quote.test.js`: a $39,005 vAuto price on a **used** vehicle with Good credit, 72 months and $3,000 down.
TSP $40,000.00 → tax $1,700.00 → registration $153.50 → OTD $41,853.50 → financed $38,853.50 → 11.0% APR → **$739.54/mo**. The same deal on a new vehicle would use 10.5% APR.

Every quote shows: *Rates are subject to credit approval. Taxes may vary on rebate amounts.*
Out-of-state quotes also show: *Out-of-state tax and registration are estimates; your state may calculate them differently.*
Every quote also has [Apply for Financing](https://www.baysidecdjrva.com/apply-for-financing.htm) and
[Value My Trade](https://www.baysidecdjrva.com/trade-in-form.htm) buttons.

## Trade-in tax credit

Verified against official 2026 DMV, DOR, and statute sources, plus Michigan Treasury Form 485 (Rev. 1-26) for reciprocal-state trade-in allowances. The flags live in `data/tax-rates.json` (`tradeCredit`) and `scripts/trade-credit.mjs`.

**Full credit** (tax the out-of-state portion on TSP minus trade value): AL, AZ, AR, CO, CT, DE, FL, GA (dealer sales), ID, IL, IN, IA, KS, KY, LA, ME, MD, MA, MN, MS, MO, NE, NV, NJ, NM, NY, NC, ND, PA, SC, SD, TN, TX, UT, VT, WA, WV, WI, WY. Maryland is included: the MDOT MVA Taxable Price bulletin (April 23, 2026) subtracts a non-leased dealer trade-in from the titling-tax base.

**No credit** (tax the full TSP): **Virginia** (Code § 58.1-2401 and [VA DMV](https://www.dmv.virginia.gov/vehicles/taxes-fees/sut)), **California** ([CDTFA](https://cdtfa.ca.gov/industry/vehicles-vessels-aircraft/vehicles.htm)), **Hawaii** (Michigan Form 485 lists Hawaii as NO; TIR 93-3 allows a deduction only when the trade-in is turned over to a Hawaii dealer, which does not apply on a Virginia dealer sale), **District of Columbia** (excise is on NADA fair market value, so a trade-in does not reduce it).

**No statewide vehicle sales tax** (credit has no effect; rate is 0%): Alaska (local tax, if a ZIP rate is on file, is treated as a full credit; local rules may vary), Montana, New Hampshire, Oregon.

**Partial / special rules:**
- **Michigan:** credit capped at **$12,000** in 2026 (the lesser of agreed-upon value or $12,000). [RAB 2026-11](https://www.michigan.gov/taxes/rep-legal/rab/2026-revenue-administrative-bulletins/revenue-administrative-bulletin-2026-11) and MCL 205.51.
- **Oklahoma:** from July 1, 2026, **3.25% excise tax is on actual sales price before trade-in** ([Service Oklahoma bulletin](https://content.govdelivery.com/accounts/OKSERVICE/bulletins/41cd9ff), 68 O.S. § 2104); **1.25% sales tax remains on the difference** (68 O.S. § 1355(2)).
- **Ohio:** credit on **new** vehicles only.
- **Rhode Island:** credit for passenger vehicles, motorcycles, and motor homes; the quote applies it unless the vehicle type is Truck.
- **Kentucky:** full credit, but used vehicles have an unmodeled 50% book-value floor; enter an override if it applies.

## Inventory

- The source is the daily vAuto **AI Inventory Feed** PDF (xlsx/csv still work as a fallback). The PDF's columns are Stock #, Vehicle (name, VIN, New/Used, Odometer, and Certified when present), Body (body style plus exterior and interior color), Price, and Photo Thumbnail.
- **Vehicle type** comes from the Body column:
  - SUV: Sport Utility
  - Truck: Crew Cab or Double Cab
  - Car: Sedan, Coupe or Hatchback
  - Van: Passenger Van
- A vehicle with **no price** shows **Call for Price** and no quote.
- Each vehicle also links to the dealer website by stock number:
  `https://www.baysidecdjrva.com/all-inventory/index.htm?search=<STOCK>`. That Dealer.com inventory search returns the single matching vehicle.
- **Similar vehicles** are the same type, priced within ±15%. The same make ranks first, then the same model, then the closest price.
- **Find by payment** works the quote math backward from a monthly goal to the highest vAuto price that fits. It filters by type (and new/used if picked) and sorts the matches by closest fit under the goal.

To refresh `data/inventory.json` from a new report:

```sh
node scripts/import-vauto.mjs path/to/report.pdf    # AI Inventory Feed (preferred)
node scripts/import-vauto.mjs path/to/report.xlsx   # .csv also works
```

A GitHub Action checks `baysidekg@gmail.com` every day at **9:00 AM** and **11:00 AM Eastern Standard Time** (10:00 AM and 12:00 PM during daylight time) for a new feed emailed by vAuto at 8:30 AM ET. It parses the PDF, updates photos, runs the tests, commits `Inventory update YYYY-MM-DD`, and republishes the site. It skips the commit when there is no new report or nothing changed, and it will not commit a parse that is empty or less than half the current inventory.

```sh
python3 scripts/import-vauto-email.py --file path/to/report.pdf   # local import with the same safety checks
```

## Sales tax data

An optional customer ZIP on the quote page and in Find by payment sets the tax and registration:

- Virginia ZIP (for example 22485) or a blank ZIP: **4.25%** tax and **$153.50** registration.
- Any other recognized US ZIP: the state's motor-vehicle tax rate when one is on file, otherwise the combined local general sales rate for that ZIP (or the state base rate), **plus Virginia's 0.10% local business tax**, and **$753.50** registration. The breakdown shows the split, for example **Tax (MD 6.60%: MD 6.50% + VA business 0.10%)**.
- In states that add county or city tax to a vehicle purchase (for example New York), the out-of-state portion is the combined state + local rate for that ZIP when one is on file (NYC **8.875%**, quoted as **8.975%** with the VA business tax). If no ZIP-level rate is on file, the label includes **state rate only; local tax may apply** rather than a silent fallback.
- South Carolina's **$500** cap applies only to the 5% infrastructure maintenance fee, after any trade-in credit. The 0.10% VA business tax is added on the full Total Selling Price, uncapped.
- A tax percent typed in by hand replaces the **total** and is not increased by the 0.10%. It is applied to the same taxable base the state's trade-in rule would use (for Oklahoma's split rate, the override is applied to the full TSP).
- **Trade-in tax credit.** Most states tax only the price minus the trade-in value when the trade is part of the dealer deal. The quote uses the trade **value**, not equity. The 0.10% VA business tax stays on the full TSP. See `scripts/trade-credit.mjs` for the per-state flag and official source.
- Invalid input is treated like a blank ZIP (Virginia defaults). The tax percent can be typed in by hand. Typing a ZIP clears any manual tax override and fills the looked-up rate immediately.

The lookup table is bundled as `data/tax-rates.json` (a 3-digit ZIP-prefix-to-state map, state base rates, ZIP-level combined rates, and a motor-vehicle rate table) so the GitHub Pages site needs no API keys.

**Motor-vehicle rates (as of November 2026).** Many states tax a vehicle purchase differently from general retail sales. Where a distinct titling, excise, highway-use, or document-fee rate applies, the tool uses that rate and ignores ZIP-level general sales-tax overrides. Rules that can be applied as a single percentage (or a simple cap) are modeled; the rest are flagged in the data and described below so a customer can type the rate by hand.

| State | Rate used | Notes, including caps or fees not fully modeled |
| --- | --- | --- |
| Alabama | 2% state + local | State vehicle rate is 2% (general is 4%); local rates still apply. Estimated as the combined general rate minus 2 points when a ZIP row exists. |
| Hawaii | 4.50% | 4% GET plus a 0.5% county surcharge in all four counties. Dealers may pass on up to 4.712%. |
| Connecticut | 6.35% | A 7.75% rate may apply over $50,000; not modeled. |
| Delaware | 5.25% | DMV document fee (no sales tax), effective October 1, 2025. |
| District of Columbia | 6.00% estimate | Excise tax is 1%–11% by unladen weight and city MPG (EVs 1%–3%). Not modeled; enter the rate for the vehicle. |
| Florida | 6.00% state | County discretionary surtax applies only to the first $5,000 and is not included (at most about $75). |
| Georgia | 7.00% | Title Ad Valorem Tax (TAVT) in place of sales tax. |
| Indiana | 7.00% | Statewide; no local sales tax on vehicles. |
| Iowa | 5.00% | Fee for new registration; sales tax does not apply. |
| Kentucky | 6.00% | Motor vehicle usage tax; statewide. |
| Louisiana | 5% state + local | State rate is **5%** as of January 1, 2025 (was 4.45%). Local parish and city taxes also apply. If no ZIP row is on file, the quote uses 5% and says local tax may apply. |
| Maryland | 6.50% + 0.10% VA business | Titling excise tax (general sales tax is 6%). Quoted as **6.60%**. A non-leased dealer trade-in reduces the 6.50% base. |
| Minnesota | 6.875% | Motor vehicle sales tax; local sales tax does not apply. A few cities have a separate local vehicle excise tax that is not included. |
| Mississippi | 5.00% | Motor vehicles and light trucks 10,000 lbs or less (general rate is 7%). Heavier-truck rates are not modeled. |
| New York | 4% state + local by ZIP, + 0.10% VA business | Combined rate of the owner's resident jurisdiction (Pub 718), plus VA business tax. NYC is **8.875%** (4% + 4.875%), quoted as **8.975%**. An upstate example is Saratoga Springs **7%**, quoted as **7.10%**. A trade-in reduces the 8.875% (or other combined) base. ZIP-to-county is an estimate; official guidance is to look up the address, not the ZIP. |
| North Carolina | 3.00% | Highway use tax. A $2,000 cap applies only to Class A/B commercial vehicles and RVs, not typical cars, SUVs, or light trucks. |
| North Dakota | 5.00% | Motor vehicle excise tax. |
| New Mexico | 4.00% | Motor vehicle excise tax (not gross receipts tax). |
| Oklahoma | 4.50% | 3.25% excise + 1.25% sales tax; no local. |
| Pennsylvania | 6% state + local in two counties | **8%** in Philadelphia (6% + 2%) and **7%** in Allegheny County (6% + 1%); 6% elsewhere. |
| South Carolina | 5.00%, **capped at $500**, + 0.10% VA business uncapped | Infrastructure maintenance fee in place of sales tax. The $500 cap applies only to the SC 5% portion after any trade-in; the 0.10% VA business tax is added on the full TSP. |
| South Dakota | 4.00% | Motor vehicle excise tax (general sales tax is 4.2%). |
| Tennessee | 7.00% state (estimate) | Local option tax applies only to the first $1,600, plus a 2.75% state single-article tax from $1,600.01 to $3,200. Those extras are not included (typically under $100). The tool no longer uses the full general combined ZIP rate, which would overstate tax on a vehicle. |
| Texas | 6.25% | Motor vehicle sales tax; no local sales tax on vehicles. |
| Utah | 4.85% state + local | Official state rate is **4.85%** (the previous 6.10% figure was a combined floor, not the state rate). Local option taxes also apply; some special resort taxes do not. |
| Vermont | 6.00% | Purchase and use tax. A $2,486 cap on heavy trucks is not applied to typical cars or light trucks. |
| West Virginia | 6.00% | Statewide titling sales tax. A flat $30 fee when the net price is under $500 is not modeled. This tool does not apply a trade-in tax credit. |

Out-of-state tax and registration remain estimates; some states use a different taxable base than the Total Selling Price, and unmodeled local rules or floors may apply.

**Sources and as-of dates**

- **Motor-vehicle rates:** Official state DMV and department-of-revenue pages and statutes (Maryland Transportation Article § 13-809; North Carolina G.S. 105-187.3; South Carolina Code § 56-3-627 / SCDMV infrastructure maintenance fee; Georgia DOR TAVT; DC DMV excise tax schedule effective February 17, 2025; Delaware DMV document fee effective October 1, 2025; Louisiana Department of Revenue 5% state rate effective January 1, 2025; Hawaii GET plus county surcharge; Tennessee auto dealership / single-article manuals; and the others listed above), corroborated by the [Pennsylvania DOR Sales and Use Tax Credit Chart (REV-227)](https://www.pa.gov/content/dam/copapwp-pagov/en/revenue/documents/formsandpublications/formsforbusinesses/sut/documents/rev-227.pdf), updated **September 12, 2026**, and Florida DOR TIP 26A01-01 / TIP 25A01-01 state vehicle-rate charts. Vehicle-rate table as of **November 2026**.
- **New York local rates:** [Publication 718](https://www.tax.ny.gov/pdf/publications/sales/pub718.pdf) (2/25), effective **March 1, 2025** (still the current edition as of November 2026), combined state+local rates by jurisdiction. ZIP-to-county from the [Census 2020 ZCTA-to-county relationship](https://www2.census.gov/geo/docs/maps-data/data/rel2020/zcta520/) (largest land-area overlap). Yonkers ZIPs 10701–10705 and 10710 use the Yonkers 8.875% city rate. NYS official guidance is to look up the address, not the ZIP; these ZIP rates are estimates.
- **Pennsylvania local rates:** Pennsylvania DOR motor vehicle sales tax: 6% statewide, plus 2% for vehicles registered in Philadelphia and 1% in Allegheny County, mapped by the same Census ZCTA-to-county file (`data/ny-pa-local-zips.json`).
- **State base rates (general sales tax, used when no vehicle-specific rate is on file):** [ReceiptEdit US State Sales Tax Dataset 2026.1](https://github.com/receiptedit/us-sales-tax-2026) (MIT), last updated **June 17, 2026**, with two corrections: Louisiana **5.00%** (effective January 1, 2025) and Utah **4.85%** (official state rate; 6.10% was a combined floor).
- **ZIP-level combined general rates:** [DeepCalc US sales-tax ZIP table](https://deepcalc.com/data/us-sales-tax/zip), dominant combined rate, primarily **2026 Q3** (Ohio 2026 Q1, Iowa 2025 Q3, Nevada 2025 Q4). Used only in states that tax vehicles at the general combined rate (for example Ohio and Washington). These are estimates, not street-level compliance rates. States such as California, Arizona, Colorado, Illinois, and Louisiana that add local vehicle tax but are not in that ZIP file fall back to the state rate with an explicit "local tax may apply" label.
- **ZIP-to-state prefixes:** USPS ZIP Code prefixes via [alecperkins/zip-state](https://github.com/alecperkins/zip-state) (CC0). Prefixes 202–205 are mapped to DC (USPS unique/government ZIPs).

To rebuild `data/tax-rates.json` from those sources:

```sh
node scripts/build-tax-data.mjs
```

That script downloads the prefix list, the ReceiptEdit state file, and the DeepCalc ZIP table, then merges the motor-vehicle rates from `scripts/vehicle-tax-rates.mjs`, applies the Louisiana and Utah base-rate corrections, and merges the New York and Pennsylvania local ZIP tables from `data/ny-pa-local-zips.json`. Re-run it when a new quarter's general rates are published, or edit `scripts/vehicle-tax-rates.mjs` when a state changes its vehicle rate, then run `node --test` and commit the updated `data/tax-rates.json`.

## Project layout

```
index.html              page shell (header, tabs, footer)
styles.css              mobile-first styles
favicon.svg
src/quote.js            quote and payment math, pure functions (browser, Node, Deno)
src/tax.js              ZIP lookup, tax rate, and out-of-state registration
src/vauto-parse.js      vAuto rows → vehicle records, body → type, name → year/make/model/trim, CSV parser
src/inventory.js        website link, similar vehicles, payment-goal finder, search
src/custom-vehicle.js   one-off custom vehicle parse/encode (staff form + shareable #/c URL)
src/ai-hook.js          rankSuggestions(): pass-through today; the AI phase plugs in here
src/ads.js              ad catalog and shop-grid interleave (Zurich Shield, Bayside Maintenance)
src/app.js              UI: shop list, vehicle quote page, find-by-payment, staff routes
src/share.js            share-link URL, first name, and saved-quote snapshots (pure helpers)
src/staff.js            Supabase client, auth, saved quotes, admin API
src/staff-ui.js         Staff, admin, and public shared-quote screens
src/supabase-config.js  project URL and the public publishable (anon) key
supabase/migrations/    Postgres schema applied to the Bayside Pricing Tool project
supabase/functions/     Edge Functions, including the pending-staff email alert
scripts/import-vauto.mjs  report (.pdf/.xlsx/.csv) → data/inventory.json
scripts/import-vauto-email.py  daily Gmail fetch + safety checks + inventory write
scripts/parse-vauto-pdf.py     AI Inventory Feed PDF → CSV
scripts/extract-pdf-thumbs.py  AI Inventory Feed PDF → assets/thumbs
scripts/lib/vauto_pdf.py       PDF row/photo parser shared by those scripts
scripts/build-tax-data.mjs  rebuild data/tax-rates.json from the public sources below
scripts/vehicle-tax-rates.mjs  motor-vehicle titling/excise rates, local-tax flags, and unmodeled caps or fees
scripts/lib/xlsx.mjs    tiny dependency-free .xlsx reader
assets/ads/             logos for promotional cards (Zurich Shield logo from zurichshield.com)
data/inventory.json     current inventory (from the latest vAuto AI Inventory Feed)
data/tax-rates.json     bundled ZIP-prefix, state, ZIP, and motor-vehicle tax table
data/ny-pa-local-zips.json  NY Pub 718 and PA local combined rates by ZIP
tests/                  node --test and Python unit tests (+ sample report fixture)
.github/workflows/test.yml  runs the tests on every push and PR, then publishes main to gh-pages
.github/workflows/vauto-import.yml  weekday-and-weekend cron: email import, test, commit, deploy
```

## Run locally

```sh
node --test                                  # Node unit tests (Node 20+)
python3 -m unittest discover -s tests -p 'test_*.py'  # PDF import tests (pymupdf + pillow)
python3 -m http.server 8080                  # then open http://localhost:8080
```

## Staff accounts and saved quotes

The static site talks to the **Bayside Pricing Tool** Supabase project (`ilvebrdfrtlmvizwrgdy`, us-east-1) with the **publishable (anon) key only**, which is safe to ship in the public repo. The service-role / secret key is never used in this site.

- **Staff** in the header opens sign in, password reset, and **Request an account** (name, email, password, optional phone).
- A new signup creates a **pending** profile. Pending and denied users can see only their own profile. After an admin approves the request, staff can save quotes, search and delete their own quotes, and copy a customer link: `https://adimego.github.io/bayside-payment-tool/#/q/<slug>`.
- When a profile is created as pending, or later set back to pending, the `notify-pending-staff` Edge Function emails the address in the `ALERT_TO` secret (currently `adam.lyons@baysideautogroup.com`) with the requester's name, email, signup time, and a link to `#/admin`. The sender stays `Bayside Pricing Tool <baysidekg@gmail.com>`. A database trigger calls the function over `pg_net`. A notification failure is logged and never blocks signup. Gmail credentials and the hook secret live in Edge Function secrets and Vault, not in this repo.
- Approved staff also get a **Custom vehicle** button on the shop page to quote a unit that is not in today's inventory (year, make, model, optional trim, new/used, selling price, optional mileage, stock, and VIN). The $995 processing fee, tax, rates, term caps, and military rebate use the same rules as in-stock vehicles. The quote is one-off: it is never added to the shop list. Copy quote link shares `#/c?...` with the vehicle in the URL, so a customer can open it without signing in and still will not see the APR.
- The shared page is read-only: the saved vehicle and payment snapshot, the usual disclaimers, **Apply for Financing** and **Value My Trade**, and a **Prices and rates subject to change** note with the saved date. It shows the customer's first name only — no staff notes, no phone or email, no other staff internals.
- **Admin** (approved admins only) has a collapsed **Pending requests** section with Approve/Deny, a compact **Users** list (search by name or email, filters by role, store, and status, sorted by name), and a collapsed **All quotes** section. Clicking a user opens a side panel (full screen on phones) with that user's role toggles, store checkboxes, email notification boxes, and Deactivate. Each change saves right away, the same as before. Close the panel with Esc, the Close button, or a click on the backdrop.
- The public cannot `select` the `quotes` table. The only anonymous read is the `get_shared_quote(slug)` RPC.

### Auth settings the dashboard still needs

The connector cannot set Auth URL Configuration. In the Supabase dashboard, open the Bayside Pricing Tool project → **Authentication → URL Configuration** and set:

- **Site URL:** `https://adimego.github.io/bayside-payment-tool/`
- **Redirect URLs:** `https://adimego.github.io/bayside-payment-tool/`, `https://adimego.github.io/bayside-payment-tool/**`

Email confirmation is on by default for hosted projects (Authentication → Providers → Email). Leave it on unless you have a reason to turn it off.

**Default email rate limits** (built-in SMTP, as of 3 Sep 2024): confirmation, recovery, and similar auth emails are limited to **2 emails per hour** combined, and you can only raise that by adding your own custom SMTP under Authentication → Emails → SMTP Settings. Signup and recovery also have a **60-second** wait between requests to the same endpoint. See [Auth rate limits](https://supabase.com/docs/guides/platform/going-into-prod#rate-limiting-resource-allocation--abuse-prevention).

### Promote the first admin

Do not guess the email. After Adam submits a staff request, run this in the Supabase SQL editor (paste his real email):

```sql
update public.profiles
set role = 'admin',
    status = 'approved',
    approved_at = now(),
    approved_by = id
where email = 'PASTE_EMAIL_HERE';
```


## Recon portal (employees only)

A used-vehicle recon board for approved staff, in the **Recon** tab. It follows five stages in a fixed order: New Arrival, CDJR Shop, Pending Approval, CDJR Shop Approved, Frontline Ready. The five stages are followed in order, and the one regular exit is Wholesale, allowed only when every line item on the current request is declined. An admin can use a recorded override to move a vehicle to any stage or to Wholesale, or to bring a Wholesale vehicle back. Non-admins still cannot skip.

**The flow.**
1. **New Arrival to CDJR Shop** (Shop). Every used or trade unit in the vAuto feed is on the board automatically.
2. **In CDJR Shop** (Shop) add, edit, and remove line items: a description, Required for state inspection or Recommended, parts cost, and labor. The vehicle page shows one total per line. "Add from saved items" copies a template onto the ticket, where it stays editable and independent. "Save as item" turns a line into a template.
3. **Request approval** moves the vehicle to Pending Approval and emails Approvers and Admins who have Approval request emails on.
4. **Approval queue** (Approver) shows Parts, Labor, and Total per line, with Approve or Decline and an optional note on each line. When no line is left pending and at least one is approved, the vehicle moves to CDJR Shop Approved by itself. If every line is declined, it stays put and Mark Wholesale is enabled (or the approver can send it back to the shop).
5. **In CDJR Shop Approved** (Shop) mark each approved line completed, then move the vehicle to Frontline Ready. Shop users with Shop stage emails on are also emailed when a vehicle enters CDJR Shop or CDJR Shop Approved.

Who approved or declined, who completed, and when are stamped by the server and shown on each line and in the vehicle timeline.

**Shop time.** Approvers and Admins get a Shop time page (Sales can see time on the cards but cannot open the metrics). It shows the rolling 30-day average time in each of the five stages, plus overall recon time from New Arrival to Frontline Ready, computed from the server-stamped stage history (`recon_metrics`). Wholesale exits are counted separately and left out of the overall average. Averages include vehicles that left that stage in the last 30 days; return visits to a stage are added together. Time in Frontline Ready appears once a unit leaves that stage (for example, when it is sold and archived).

**Customer work sheet.** Every recon user (Sales, Shop, Approver, Admin) can print a work sheet from a vehicle page (`window.print`). It shows dealership branding, the year, make, model, VIN, and stock, and each completed item with its Required or Recommended flag and completion date. It uses the Sales-safe read path, so costs, approver names, and declined or pending items never appear.

**Roles.** An admin ticks Shop, Approver, Sales, and Admin boxes per person on the **Admin** page, any time, several at once, and can set each person's email notification toggles there. Staff can also change their own toggles on **My quotes**. **Admin includes every Shop and Approver permission** (the database treats an admin as holding both), but the stage order and the Wholesale rule still apply to admins. Admins are not sent Shop stage emails unless that toggle is on, so they are not flooded. Sales is read-only: it sees the board, the history, and the approved and completed lines with their Required or Recommended flag, and never sees costs or pending lines. Users with no role do not see the Recon tab. Saved items: Shop and Admin create and edit, only Admin deletes.

**Database** (`supabase/migrations`): `user_roles`, `recon_vehicles`, `recon_stage_events` (append-only), `recon_work_requests`, `recon_work_items`, `recon_approvals` (append-only), and `recon_saved_items`. Stage order, roles, Wholesale, and the who-and-when stamps are enforced in Postgres with triggers and `SECURITY DEFINER` functions, so the browser cannot get around them. Browsers can only read tables (saved items also take RLS-checked writes). Every other change goes through an RPC: `recon_move_stage`, `recon_add_vehicle`, `recon_add_item`, `recon_update_item`, `recon_remove_item`, `recon_complete_item`, `recon_decide_item`, `recon_mark_wholesale`, `recon_vehicle_work` (the Sales read path, now including the completion date), `recon_metrics`, `recon_admin_move` (admin override), `admin_set_roles`, `recon_get_notify_prefs`, `recon_set_notify_prefs`, `recon_archive_list`, `recon_vehicle_quotes`, and `recon_restore_vehicle`.

**Stage emails.** A trigger on stage history calls the `notify-pending-approval` Edge Function over pg_net when a vehicle enters CDJR Shop, CDJR Shop Approved, or Pending Approval (including an admin override into those stages), using the same Vault secret and Gmail app password as `notify-pending-staff`. One email is sent per event, with recipients in Bcc. Shop stage emails go to approved users with the Shop role whose Shop stage toggle is on (default on for that role). Approval request emails go to approved Approvers and Admins whose Approval request toggle is on (default on). Admins do not receive Shop stage emails unless they turn that toggle on. Each email names the year, make, model, stock, new stage, and who moved the vehicle, and links to the vehicle page. A missing secret or a failed call is logged and never blocks the stage move.

**Email only.** Recon stage alerts are sent by email only. Text alerts through carrier email-to-text gateways (such as `vtext.com`) were removed on December 17, 2026, because Verizon is ending email-to-text and the gateway addresses were bouncing. The `notify-pending-approval` Edge Function (version 6) ignores any `texts` list and drops carrier gateway addresses from the email recipients. The database no longer builds text recipients: `private.recon_stage_texts`, `recon_set_text_prefs`, `recon_sms_carriers`, `private.normalize_mobile`, and `private.sms_carriers` are dropped, and the stored mobile numbers, carriers, and text alert switches were deleted with their columns (`recon_notify_prefs.mobile_phone`, `sms_carrier`, `text_alerts`). The phone, carrier, and Text alerts fields are gone from **My quotes** and the **Admin** user panel. People who relied on texts should turn on the matching email switch (Shop stage emails or Approval request emails).

**Intake.** Every Used unit in `data/inventory.json` is a recon vehicle. A pg_cron job (`recon-sync-inventory`, hourly from 6:10 AM to 4:10 PM Eastern) reads the published inventory file and adds new used arrivals to New Arrival. It needs no secret and is safe to run repeatedly. Units that leave the feed are archived (never deleted), and archived units that come back are restored with their history, work, and quotes intact. Wholesale is sticky: the sync never takes a Wholesale unit back out of Wholesale and never adds a second record for its stock in the same store. A feed with under half of the active units is ignored, so one bad import cannot archive the lot.

**Archive.** The Recon **Archive** (`#/recon/archive`) lists units that left the process: vehicles archived after they left the inventory, Wholesale exits, and Frontline Ready units that later sold. Each row shows when and why it left, approved work, and how many saved quotes are still attached. Opening one is read-only: stage history, line items and approval stamps, the customer work sheet, and those quotes. Sales still do not see costs. An admin can restore an archived unit to the board; if its stock is already back in the used feed, the sync does that automatically. A Wholesale unit has a **Put back in the process** form instead (Approvers and Admins, short reason required, recorded in the history with who and when, via `recon_return_from_wholesale`). It returns the unit to its last stage and sends no stage alert. The search bar on the Recon tab also looks in the archive (stock, VIN, year, make, or model) and labels those hits Archived. Saved payment-tool quotes stay after a unit is sold. They are matched by stock number (any case) and/or VIN on the quote's vehicle snapshot. Quotes with neither a stock nor a VIN, such as a custom one-off, stay on My quotes and are not attached to a recon vehicle. Nothing in the inventory sync deletes quotes, vehicles, history, line items, or approvals.

**Stores (multi-store recon).** Recon covers the five Bayside Auto Group stores: CDJR VA (`cdjr-va`, King George, owns all older data), Ford, KIA, Prince Frederick, and CDJR MD, kept in the `stores` table. Roles stay global (Shop, Approver, Sales, Admin). Store access is separate and lives in `user_stores`: admins see every store; everyone else sees only the stores an admin assigned on the **Admin** page (a **Stores** row of checkboxes under each person's roles). A new user with a role but no store sees nothing until an admin assigns one. Row security enforces it: `private.visible_store_ids()` feeds every recon table policy, and write triggers (`recon_store_guard_vehicle`, `recon_store_stamp`) stop a signed-in user from changing another store's vehicles even through the SECURITY DEFINER functions. The cron job and the inventory sync run with no user, so they bypass the guard. Stock numbers are unique per store, not globally, so links to a vehicle in any store except CDJR VA carry `?store=<code>` (CDJR VA links are unchanged). Every store uses the same internal stages; only the label changes, so "CDJR Shop" reads "<store short name> Shop" in the UI (change a store's `short_name` to rename it). The Recon tab has a store switcher (one store shows just its name; admins also get **All stores**). Saved items are shared across stores. The work sheet prints "Bayside Auto Group" plus the store's name, address, and phone from the `stores` table. The public inventory and payment pages and `data/inventory.json` stay CDJR VA only. **Ford feed:** the vAuto report "AI Inventory Feed - Ford" is imported by the same `vauto-import.yml` runs into `data/inventory-ford.json`, with its own state file `data/vauto-import-state-ford.json` and thumbnails in `assets/thumbs/ford/`. Each store only reads emails whose subject matches it, so a Ford report never lands in `data/inventory.json`. The hourly `recon-sync-inventory` job syncs every enabled row in `private.recon_store_feeds` (CDJR VA from `data/inventory.json`, Ford from `data/inventory-ford.json`); one store's failure does not stop the others. Recon shows Ford photos from the Ford feed. **Prince Frederick feed:** the vAuto report "AI Inventory Feed - PF" is imported the same way into `data/inventory-prince-frederick.json`, with state file `data/vauto-import-state-prince-frederick.json` and thumbnails in `assets/thumbs/prince-frederick/`, and is synced hourly into the Prince Frederick store. The workflow stages every `data/inventory-*.json` and `data/vauto-import-state-*.json` file. **CDJR MD feed:** the vAuto report "AI Inventory Feed - CDJR MD" (Bayside Chrysler Dodge Jeep Ram Annapolis) is imported the same way into `data/inventory-cdjr-md.json`, with state file `data/vauto-import-state-cdjr-md.json` and thumbnails in `assets/thumbs/cdjr-md/`, and is synced hourly into the CDJR MD store. Recon shows CDJR MD photos from the CDJR MD feed. **KIA feed:** the vAuto report "AI Inventory Feed - KIA" (Kia of Waldorf) is imported the same way into `data/inventory-kia.json`, with state file `data/vauto-import-state-kia.json` and thumbnails in `assets/thumbs/kia/`, and is synced hourly into the KIA store. Recon shows KIA photos from the KIA feed. All five stores now have a recon feed. Not done yet: a per-store metrics start, a stores editor, per-store logos, and email/text copy (the notify Edge Function is not in this repo, so those messages still say "CDJR Shop").

**Lines added later.** Shop and Admin can add work lines to any active recon vehicle, at any stage (not Wholesale, not archived), with the same **Add a line** form and **Add from saved items** on the vehicle page. The existing `recon_add_item` RPC was extended for this and stamps who and when. Outside CDJR Shop the line is marked **Added later** (badge with the time added), stays pending, and is logged in the history as "Line added by X". Adding lines sends nothing. When at least one pending line has not been sent, and the vehicle is not in CDJR Shop, a **Send approval request** button appears under the lines. It sends one request for all of those lines together (`recon_send_approval_request`), logs "Approval request re-sent by X", and the vehicle stays in its stage. The alert goes to that store's approvers through the existing `notify-pending-approval` path and preferences. The email lists the new lines with amounts; the text is short and has no amounts. In CDJR Shop the existing **Request approval** button still moves the vehicle to Pending Approval. A vehicle in another stage with sent late lines shows in the approval queue, labeled with its stage. Approvers can decide those lines there or on the vehicle page, and Approve all / Decline all covers the pending lines only. Deciding late lines never moves the vehicle unless it is in Pending Approval. Running totals include the new lines. In CDJR Shop the old behavior is unchanged.

**Checks.** `tests/recon-core.test.js` and `tests/recon-stores.test.js` cover the board and store logic. `supabase/tests/recon_rls_checks.sql` (roles, stages, history) `supabase/tests/recon_workflow_checks.sql` (line items, saved items, approvals, completion, the Sales path, Admin, stage-entry email and text recipients, notification opt-outs, the archive, and quote matching), `supabase/tests/recon_store_checks.sql` (store scoping: cross-store reads and writes blocked, assignments, per-store stock, the sync with a store id, metrics by store), and `supabase/tests/recon_metrics_checks.sql` (shop-time metrics, the 30-day window, Wholesale exclusion, and the work sheet path) are rollback-only permission tests, run through the SQL editor or the Supabase connector. They end in an error on purpose so nothing is saved, and the error text holds the results.

## Ad cards

The shop grid shows a promotional card after every 6 vehicles, and the vehicle quote page shows the same cards next to the payment summary. Compact cards use the same grid cell and shape as a vehicle card (logo where the photo goes, headline, one short line, and a Learn more button). Clicking the card or Learn more opens an accessible dialog with the full benefits, the ask line, and the external link (Escape, backdrop, or Close dismisses it and returns focus). Ads are not vehicles, so filters, sorting, counts, and Find by payment are unchanged. The catalog lives in `src/ads.js` (`ADS`); add an entry (and a logo under `assets/ads/` when needed) to show another card. Cards rotate when more than one ad is listed.

Zurich Shield wording and colors come from [zurichshield.com](https://www.zurichshield.com/). Bayside Maintenance describes oil change and tire rotation plans at the store, with no prices or coverage terms.

## Upcoming phases

1. **AI vehicle suggestions.** A Supabase Edge Function ranks the payment-goal matches by fit and explains each pick in plain words. It plugs in at `rankSuggestions()` in `src/ai-hook.js`. Payments always come from `src/quote.js`, never from the AI.
2. **Launch.** Add a custom domain and link the tool from baysidecdjrva.com.

## Notes

- The service-role / secret key must never be committed. The publishable (anon) key is meant to be public and is in `src/supabase-config.js`.
- All figures are estimates, not an offer of credit.

**Line notes.** Shop, Approvers, and Admins can add notes to any line item through `recon_add_item_note`. Notes are append-only and stamped by the server with the author and time. They show as a thread under the item on the vehicle page, the approval queue, and archived vehicles. Sales see notes unless the note is marked as mentioning costs or contains a dollar amount. Notes never appear on the customer work sheet.

**Wholesale anytime.** Approvers and Admins can move a vehicle to Wholesale from any active stage with a short reason, even when some lines are not declined. The reason is logged in the stage history as a Wholesale move with who and when. Line items keep their status, and the open request is closed. The old path (Pending Approval with every line declined) still works and doesn't need a reason. Shop and Sales can't do this.

**Times and metrics start.** All recon times use days, hours, and minutes (for example `2d 4h 15m`, `3h 20m`, `45m`, `<1m`). Averages count only time on or after the metrics start, stored in `private.recon_settings` and set to Dec 8, 2026 00:00 Eastern. A stint that started earlier is clipped at the start. Time in stage on the board, vehicle page, and approval queue also counts from the later of stage entry and the metrics start. Admins can reset the start on the Shop time page.

**Bulk decisions.** In Pending Approval, Approvers and Admins can Approve all or Decline all on the vehicle page and in the approval queue. The bulk call runs the single-line decision for each undecided line in the open request, in one transaction, so each line gets its own approval row and the automatic move to CDJR Shop Approved and the all-declined Wholesale path work as before. Decline all takes an optional note, stored on each approval row. In CDJR Shop Approved, Shop and Admin can Mark all completed; per-line completion already existed and does not advance the stage, and the bulk version does not either.

**Costs in notes and on the work sheet.** The "Mentions costs" checkbox is gone and the column is kept but unused. Sales see every note, with dollar amounts replaced by "[cost hidden]". The printable customer work sheet lists only completed work and masks dollar amounts in descriptions; it has no cost columns and no notes.

**Work totals.** Shop, Approver, and Admin see a totals block under the work items on the vehicle page (including archive detail) and in the approval queue: Recommended (every line, all requests), Declined, the running total (Recommended minus Declined, labeled "Approved" once nothing is pending or "Approved + pending" while lines are pending), and "Approved so far" while lines are pending. The queue also splits each total into parts and labor. Board cards show the compact running total for those roles. Totals are summed in the browser from `recon_work_items`, which row security limits to staff, so Sales get no rows and see no totals. The customer work sheet has no totals.

## Store Admin

A **Store Admin** is an admin for specific stores only. On the **Admin** page, a global Admin opens a user and ticks any number of stores under **Store Admin at**. Ticking a store also gives that person access to it. One person can be Store Admin at several stores, and at other stores they can see they keep only their normal roles.

At a Store Admin store they can do what an Admin can: Shop and Approver work, RO #, additional tasks, Admin moves to any stage or Wholesale, restoring archived vehicles, the Wholesale list, reports for those stores, and managing that store's users (approve, deny, deactivate, roles except Admin, store access within their stores, notification settings).

They cannot give or become a global Admin, grant Store Admin, change a global Admin or another Store Admin, change their own roles or stores, manage anyone who belongs to a store outside their Store Admin stores, change the global metrics start, delete shared saved items, or see saved quotes. The payment tool Admin page stays global-Admin only. Store Admin is stored per store in `public.user_store_admins` and enforced in the database. Removing a person's access to a store also removes Store Admin there. Pending access-request emails still go only to the existing admin address. Store Admins get approval-request emails for their stores by default, like Admins.

Checks: `supabase/tests/recon_store_admin_checks.sql` (rollback-only).

A Store Admin can manage and read only users who have at least one store, where every store belongs to that Store Admin's stores. They cannot remove a user's last store. They can approve a new pending request that has no store only by assigning it to one or more of their own stores in the same action (**Approve and assign**). Denying unassigned requests, and changing other accounts without a store, stays with global Admins. Additional checks: `supabase/tests/recon_store_admin_scope_checks.sql`.
