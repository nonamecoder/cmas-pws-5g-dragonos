# Safety and legal notes

1. **This tool transmits on licensed spectrum.** The default config uses band n28
   (768 MHz). Operating it outside a closed Faraday cage is illegal in most
   jurisdictions and will interfere with commercial networks.

2. **PWS messages are unauthenticated.** Any phone that camps on the cell will
   display the alert. Phones treat message id 4370 (Presidential) as
   non-dismissible — it will hijack the screen of every phone in range. That is
   the point of the demonstration, and also why it must never leak out of the cage.

3. Keep the antennas inside the cage with the test phone, verify no leakage with a
   second phone outside the cage, and keep TX power as low as the test allows.

4. Do not change the PLMN away from the test PLMN (`001/01`) to impersonate a real
   carrier. Do not aim the alert text at panic (no fake evacuation orders outside
   the lab) — even in a cage, photos of a fake alert travel.

5. You are responsible for compliance with local spectrum law. This repository is
   for controlled security research only.
