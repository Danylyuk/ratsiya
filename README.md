# Ratsiya: translating walkie-talkie (iOS spike)

A push-to-talk app where each person speaks and hears their own language: press, speak, release, and the other phone plays the translation. This repo holds the product spec (v0.2) and a technical spike that proves the pipeline on iOS.

**Status:** technical spike. Builds; not yet field-tested.

## Spike pipeline
- Speech recognition on device (Speech framework)
- On-device translation (Translation framework)
- Speech output of the translated phrase
- Phone-to-phone link for nearby devices (Multipeer Connectivity)

## Product principles from the spec
One gesture instead of an interface; no accounts; the user keeps eye contact with the other person, not the screen; works in noisy places because push-to-talk decides who speaks.

## Stack
Swift, SwiftUI, XcodeGen (`project.yml`).

---

More projects: [github.com/Danylyuk](https://github.com/Danylyuk)
