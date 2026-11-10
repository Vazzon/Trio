# Glossary

**Loop cycle** — one run of the algorithm (~every 5 min): read glucose, compute, enact temp basal / SMB. _Avoid_: tick, iteration.
**oref** — the OpenAPS reference algorithm Trio runs (Swift port in `OpenAPSSwift/`).
**SMB** — super micro bolus: a small automatic bolus the loop gives on its own.
**IOB** — insulin on board: insulin still acting.
**COB** — carbs on board: logged carbs not yet absorbed.
**ISF** — insulin sensitivity factor (mg/dL per unit). _Avoid_: correction factor.
**CR** — carb ratio (g per unit).
**FPU** — fat-protein unit: fat and protein converted into delayed carb-equivalent entries (`isFPU`).
**Meal entry** — carbs/fat/protein/note saved through the Treatments screen. _Avoid_: carb log, treatment (treatment also covers boluses).
**Voice meal entry** — this branch's feature: speech → parsed items → pre-filled meal entry, confirmed by the user.
**Upstream** — `nightscout/Trio`. **Fork** — `Vazzon/Trio`, the repo GitHub Actions builds to TestFlight.
