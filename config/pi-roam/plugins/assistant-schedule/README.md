# Assistant schedule

Gen's self-managing assistant: schedule wakes on Pi Roam's own Durable scheduler

## Develop

```sh
npm install --ignore-scripts
npm run format
npm run check
npm test
```

`npm test` runs the schedule calculation unit tests.

## Formal verification

`formal/wake_lifecycle.tla.ts` models the bounded Durable wake lifecycle
(arming, firing, one-off completion, repeating re-arm, abort, and
conversation-loss failure) and is checked with tla-ts. Retry request-ID
stability is covered by unit tests. `npm run check` runs the model check
alongside TypeScript, Biome, and `pi-roam plugin check`.
