# Learning the Ghostless Backend — A Guided Tour

> A from-scratch walkthrough for a junior/mid engineer. The [README](README.md) is the
> *reference manual*; this is the *map and the guided hike*. Read this top-to-bottom once,
> opening each linked file as it comes up. By the end you'll understand the whole system.

---

## 0. The one big idea (read this twice)

Most dating apps rank people by looks. **Ghostless ranks people by behaviour** — how fast
you reply, how deep your messages are, whether you ghost people. That behaviour is distilled
into a single label called a **Zone**, and the app shows you people whose zone is compatible
with yours.

Everything in this backend exists to support that one loop:

```
you chat  →  we measure your behaviour  →  we put you in a Zone  →  we match zones
   ▲                                                                      │
   └──────────────────────── you chat with your matches ◀────────────────┘
```

Keep that loop in your head. Every file you read is one piece of it.

---

## 1. Prerequisites — the mental models you need first

You don't need to be an expert, but you should recognise these five ideas. If one is fuzzy,
skim its docs for 10 minutes before continuing.

| Concept | One-sentence version | Why it's here |
|---|---|---|
| **NestJS** | An opinionated Node framework: you write `Controllers` (HTTP routes), `Services` (logic), and `Modules` (wiring), and Nest injects dependencies for you. | Every service is a Nest app. |
| **Monorepo** | One git repo holds many apps + shared libraries. | 6 services + 5 libs live together; see [nest-cli.json](nest-cli.json). |
| **Microservices** | Instead of one big app, you run several small ones that each own one job and talk over the network. | Auth, users, chat, scoring, matching are separate processes. |
| **Kafka** | A durable message log: one service "publishes" an event, others "subscribe" and react later. | Decouples *chatting* from *scoring*. |
| **Prisma** | A type-safe database client generated from a schema file. `prisma.user.findUnique(...)` instead of raw SQL. | Single source of DB truth: [prisma/schema.prisma](prisma/schema.prisma). |

**The golden rule of this codebase:** *synchronous things (login, sending a message) happen
over HTTP; slow side-effects (recomputing scores) happen over Kafka.*

---

## 2. The map — what each piece does

### The six services (`apps/`)

Think of them as employees, each with one responsibility:

| Service | Port | "I am responsible for…" | Start here |
|---|---|---|---|
| **api-gateway** | 3000 | "I'm the front door. Every request comes to me and I forward it to the right service." | [proxy.middleware.ts](apps/api-gateway/src/proxy/proxy.middleware.ts) |
| **auth-service** | 3001 | "I prove who you are and hand out tokens." | [auth.service.ts](apps/auth-service/src/auth/auth.service.ts) |
| **user-service** | 3002 | "I own your profile, photos, and onboarding." | [users.service.ts](apps/user-service/src/users/users.service.ts) |
| **chat-service** | 3003 | "I store messages and push them live over WebSocket." | [chat.service.ts](apps/chat-service/src/chat/chat.service.ts) |
| **scoring-service** | 3004 | "I do the math: I turn your messages into RTS/EDS/GI scores and a Zone." | [scoring.service.ts](apps/scoring-service/src/scoring/scoring.service.ts) |
| **matching-service** | 3005 | "I rank who you should meet, and I create matches." | [matching.service.ts](apps/matching-service/src/matching/matching.service.ts) |

### The five shared libraries (`libs/`)

Code multiple services need, written once:

| Library | What it gives everyone |
|---|---|
| **`@ghostless/contracts`** | The shared "vocabulary": the `Zone` enum, Kafka topic names, and event payload types. [libs/contracts/src](libs/contracts/src) |
| **`@ghostless/database`** | One configured Prisma client. [libs/database/src](libs/database/src) |
| **`@ghostless/kafka`** | A thin wrapper to publish/subscribe to Kafka. [libs/kafka/src](libs/kafka/src) |
| **`@ghostless/common`** | The JWT guard, the `@CurrentUser()` decorator, and the question classifiers. [libs/common/src](libs/common/src) |
| **`@ghostless/network`** | A `fetch` wrapper for outbound HTTP (used by the HuggingFace classifier). [libs/network/src](libs/network/src) |

> 💡 **How to read a Nest service.** Each service folder has the same shape:
> `main.ts` (boots the app) → `app.module.ts` (wires it together) → a feature folder with
> a `*.controller.ts` (routes), `*.service.ts` (logic), and `*.module.ts` (wiring).
> Always open them in that order.

---

## 3. The database is the centre of gravity

Before any code, **read the schema** — it's the shared reality every service reads and writes:
[prisma/schema.prisma](prisma/schema.prisma). The tables you must know:

- **`User`** — login identity (email/google id, password hash).
- **`UserProfile`** — what you show the world (name, bio, tags, gender, photos).
- **`UserMetrics`** — your behavioural scores + current `zone`. **Only scoring-service writes this.**
- **`Match`** — a connection between two users (`userAId` < `userBId`, always sorted).
- **`MatchInterest`** — one "swipe right". Two opposite rows = a match.
- **`Message`** — one chat message (`isQuestion`, `readAt`).

> 🔑 **Mental hook:** `UserProfile` = who you *say* you are; `UserMetrics` = who you *actually* are
> (measured from behaviour). Discovery uses both.

---

## 4. Three end-to-end traces (the heart of this guide)

The fastest way to understand a system is to follow one request all the way through. Do these
three, with the files open, in order.

### Trace A — "I sign up and finish onboarding"

1. App sends a Google token (or email/password) to `POST /auth/google` → gateway forwards to
   auth-service → [auth.controller.ts](apps/auth-service/src/auth/auth.controller.ts).
2. [auth.service.ts](apps/auth-service/src/auth/auth.service.ts) `loginWithOAuth`: verifies the
   token, **creates the User**, then `ensureProfileAndMetrics` creates empty `UserProfile` +
   `UserMetrics` rows, then `issueTokens` returns an **access token** (15-min JWT) and a
   **refresh token** (random, only its SHA-256 hash is stored).
3. The app calls `POST /users/onboarding` → [users.service.ts](apps/user-service/src/users/users.service.ts)
   `completeOnboarding` saves gender/seeking/tags and flips `onboardingComplete = true`.

**Take-away:** every new user starts with a metrics row defaulted to zone `STEADY`.

### Trace B — "I send a message" (this is the magic loop)

1. `POST /matches/:matchId/messages` → [chat.controller.ts](apps/chat-service/src/chat/chat.controller.ts)
   → [chat.service.ts](apps/chat-service/src/chat/chat.service.ts) `sendMessage`:
   - saves the `Message`,
   - runs a **fast** multilingual question-check ([multilingual-heuristic.classifier.ts](libs/common/src/question-classifier/multilingual-heuristic.classifier.ts)),
   - **publishes a `MESSAGE_SENT` Kafka event** and pushes the message to Redis (for live WebSocket delivery),
   - returns immediately. *The user never waits for scoring.*
2. scoring-service is subscribed: [message-events.consumer.ts](apps/scoring-service/src/consumers/message-events.consumer.ts)
   bumps the message count and **enqueues a recalc job** (BullMQ, debounced so 10 fast messages = 1 recalc).
3. The job runs [scoring.service.ts](apps/scoring-service/src/scoring/scoring.service.ts) `recalculateUser`:
   - reads the user's messages and their conversations,
   - computes **RTS** (reply speed), **EDS** (depth), **GI** (ghosting), **reciprocity** — pure math in
     [metrics-calculator.ts](apps/scoring-service/src/scoring/metrics-calculator.ts),
   - asks [zone-classifier.ts](apps/scoring-service/src/zone/zone-classifier.ts) for a new zone,
   - if the zone genuinely changed (after a 2-run "soft transition"), **publishes `USER_ZONE_CHANGED`**.
4. matching-service hears `USER_ZONE_CHANGED` ([zone-changed.consumer.ts](apps/matching-service/src/consumers/zone-changed.consumer.ts))
   and updates its in-memory zone cache — so your next discovery is instantly up to date.

**Take-away:** chatting is fast because scoring is *asynchronous*. Trace this one until it clicks —
it's the whole product.

### Trace C — "I swipe right and it's a match"

1. `POST /discovery/:toUserId/interest` → [matching.service.ts](apps/matching-service/src/matching/matching.service.ts)
   `expressInterest`: saves a `MatchInterest`, then checks if the *other* person already liked you.
2. If yes → `createMatch` writes a `Match` row and publishes `MATCH_CREATED`.
3. scoring-service ensures both users have metrics rows and re-scores them.
4. Back in discovery (`GET /discovery`), `discovery()` ranks candidates:
   `score = sharedTags + zoneCompatibility + similarSpeed − ghostPenalty`, after two gates
   (zone-compatibility ≥ 0.5, and a hard ghost gate). Read the scoring loop slowly — it's ~40 lines and
   contains the entire matching philosophy.

---

## 5. Suggested reading order (copy this checklist)

Open these in order. Don't just skim — for each, ask "what does it read, what does it write?"

```
[ ] prisma/schema.prisma                     ← the data reality
[ ] libs/contracts/src/enums.ts              ← what a Zone is
[ ] libs/contracts/src/events.ts + topics.ts ← the Kafka vocabulary
[ ] libs/common/src/guards/jwt-auth.guard.ts ← how auth is enforced everywhere
[ ] apps/api-gateway/src/proxy/proxy.middleware.ts  ← the front door
[ ] apps/auth-service/src/auth/auth.service.ts      ← Trace A
[ ] apps/chat-service/src/chat/chat.service.ts      ← Trace B (part 1)
[ ] apps/scoring-service/src/scoring/metrics-calculator.ts  ← the pure math
[ ] apps/scoring-service/src/scoring/scoring.service.ts     ← Trace B (part 2)
[ ] apps/scoring-service/src/zone/zone-classifier.ts        ← scores → zone
[ ] apps/matching-service/src/matching/matching.service.ts  ← Trace C
[ ] apps/matching-service/src/zone/zone-compatibility.matrix.ts  ← the match table
```

---

## 6. Concept glossary (your cheat sheet)

- **Zone** — one of `GHOST_TOWN, CHILL, STEADY, PULSE, SPARK`. Everyone starts at `STEADY`.
- **RTS / EDS / GI / Reciprocity** — the four behaviour scores, each 0–1. (Response-Time, Engagement-Depth, Ghost-Index, send-balance.)
- **Composite score** — `0.40·RTS + 0.35·EDS + 0.25·Reciprocity − 0.20·GI`.
- **Soft transition** — a zone change must be proposed **twice in a row** before it sticks (prevents flip-flopping). See `applySoftTransition`.
- **Optimistic concurrency** — `UserMetrics.revision` is a version number. A write only succeeds if the version hasn't changed since you read it; if it lost the race you get `'stale'` and retry. This lets multiple workers score safely.
- **Recalc queue** — a Redis/BullMQ queue that *debounces* scoring so a burst of messages causes one recalculation, not ten.
- **Event vs request** — if a service needs an *answer now*, it's HTTP; if it's a *fire-and-forget side effect*, it's a Kafka event.

---

## 7. Run it and poke it

Full setup is in the [README](README.md#quick-start), or just:

```bash
./dev-all.sh          # brings up infra, migrates, runs all 6 services + the app
```

Then **learn by observing**:
- Open the **Redpanda Console** at http://localhost:8080 → watch events flow as you chat.
- Open `GET http://localhost:3000/docs/services` → every service's Swagger to try endpoints.
- Send a few messages, then query the DB (`npm run prisma:studio`) and watch `user_metrics` change.

---

## 8. Exercises (do these to *own* the knowledge)

1. **Trace a value.** Send a message in the app, then find where `isQuestion` gets set (hint: two places — a fast heuristic and a later refine job). Why two?
2. **Break and observe.** Temporarily lower `SOFT_TRANSITION_RUNS` to 1 in scoring.service. Send messages and watch zones change faster. Revert.
3. **Add a field.** Add a `nickname` to `UserProfile`: edit the schema, run `npm run prisma:migrate`, expose it in `users.service.ts`. This teaches the full schema→client→API flow.
4. **Follow an event.** In Redpanda Console, find a `MESSAGE_SENT` event and trace which consumer group reads it ([message-events.consumer.ts](apps/scoring-service/src/consumers/message-events.consumer.ts)).

---

## 9. Gotchas & sharp edges (save yourself hours)

- **Only scoring-service writes `UserMetrics`.** Don't write zones from anywhere else.
- **The gateway does not validate JWTs** — each downstream service runs `JwtAuthGuard` itself. (The gateway is *just* a router.)
- **`/internal/*` routes are unauthenticated** and are deliberately **not** exposed through the gateway — they're for private service-to-service use only.
- **Kafka consumers read only *new* messages** (`fromBeginning: false`); the hourly cron in [scoring.job.ts](apps/scoring-service/src/scoring/scoring.job.ts) is the safety net that repairs missed events.
- **Scores are 0–1, the composite can be slightly negative** (the GI penalty). That's expected.
- A metrics recalc returning `'stale'` is **normal** — it just means another worker won and this one will retry.

---

*Next:* once this clicks, read the frontend's `LEARNING_GUIDE.md` to see how the app consumes
all of this — the two guides are designed to be read back-to-back.
