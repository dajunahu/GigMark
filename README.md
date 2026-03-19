# GigMark

GigMark is a Stacks smart contract that builds portable, on-chain reputation credentials for freelancers. Every completed gig produces a verifiable score across three dimensions: work quality, communication reliability, and deadline adherence. These scores aggregate into a single composite credential that travels with the freelancer across any platform or client relationship that queries the chain.

---

## Table of Contents

- [Features](#features)
- [Scoring Model](#scoring-model)
- [Error Codes](#error-codes)
- [Contract Functions](#contract-functions)
  - [Admin Functions](#admin-functions)
  - [Registration Functions](#registration-functions)
  - [Gig Lifecycle Functions](#gig-lifecycle-functions)
  - [Review Functions](#review-functions)
  - [Read-Only Functions](#read-only-functions)
- [Data Structures](#data-structures)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [License](#license)

---

## Features

- Freelancer and client registration with on-chain profiles
- Structured gig lifecycle: open, in-progress, completed, disputed, cancelled
- Automatic deadline adherence scoring derived from block height timestamps
- Weighted composite reputation score (quality 40%, reliability 35%, adherence 25%)
- Dispute resolution system with whitelisted arbitrators
- Penalty reviews applied automatically when a dispute is upheld against a freelancer
- Portable reputation credential queryable by any on-chain or off-chain consumer
- Per-freelancer and per-client indexed gig history (up to 500 entries each)
- Global contract statistics endpoint
- Owner-controlled pause mechanism for emergency stops

---

## Scoring Model

### Component Scores

| Dimension | Source | Range |
|---|---|---|
| Quality | Client-submitted (1-10) | 1 to 10 |
| Reliability | Client-submitted (1-10) | 1 to 10 |
| Adherence | Auto-computed from block height | 1, 4, 7, or 10 |

### Adherence Score Tiers

| Delivery Timing | Score |
|---|---|
| At or before deadline | 10 |
| Within 144 blocks (~1 day) after deadline | 7 |
| Beyond the 144-block grace window | 4 |
| Not completed / disputed | 1 |

### Composite Score Formula

```
composite = (quality x 40) + (reliability x 35) + (adherence x 25)
```

The composite is stored on a 0-1000 scale. Divide by 100 to obtain the human-readable 0.00-10.00 value. A freelancer with perfect scores in all three dimensions achieves a composite of 1000 (10.00).

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | ERR-NOT-AUTHORIZED | Caller lacks permission for the action |
| u101 | ERR-ALREADY-REGISTERED | Principal is already registered |
| u102 | ERR-NOT-REGISTERED | Principal is not registered |
| u103 | ERR-GIG-NOT-FOUND | Gig ID does not exist |
| u104 | ERR-GIG-ALREADY-EXISTS | Gig ID collision (internal) |
| u105 | ERR-INVALID-STATUS | Gig is not in the required status for this action |
| u106 | ERR-ALREADY-REVIEWED | A review already exists for this gig |
| u107 | ERR-INVALID-SCORE | Score is outside the 1-10 valid range |
| u108 | ERR-NOT-CLIENT | Caller is not the client for this gig |
| u109 | ERR-NOT-FREELANCER | Caller is not the freelancer for this gig |
| u110 | ERR-GIG-NOT-COMPLETED | Gig must be in COMPLETED status |
| u111 | ERR-DEADLINE-PASSED | Deadline block has already passed |
| u112 | ERR-DEADLINE-NOT-PASSED | Deadline block has not yet passed |
| u113 | ERR-SELF-REVIEW | Client and freelancer cannot be the same principal |
| u114 | ERR-CONTRACT-PAUSED | Contract is paused; no writes permitted |

---

## Contract Functions

### Admin Functions

#### `set-paused`

```clarity
(set-paused (paused bool))
```

Pauses or unpauses the contract. When paused, all state-changing functions are blocked. Only the contract owner may call this.

| Parameter | Type | Description |
|---|---|---|
| paused | bool | true to pause, false to unpause |

Returns: `(ok bool)`

---

#### `set-arbitrator`

```clarity
(set-arbitrator (arbitrator principal) (active bool))
```

Adds or removes a principal from the arbitrator whitelist. Arbitrators are permitted to resolve disputed gigs. Only the contract owner may call this.

| Parameter | Type | Description |
|---|---|---|
| arbitrator | principal | The address to grant or revoke arbitrator status |
| active | bool | true to activate, false to deactivate |

Returns: `(ok bool)`

---

### Registration Functions

#### `register-freelancer`

```clarity
(register-freelancer (display-name (string-ascii 64)))
```

Registers the transaction sender as a freelancer. Each principal may only register once. The registration block height is stored for credential provenance.

| Parameter | Type | Description |
|---|---|---|
| display-name | string-ascii 64 | Human-readable name for the freelancer profile |

Returns: `(ok principal)`

---

#### `register-client`

```clarity
(register-client (display-name (string-ascii 64)))
```

Registers the transaction sender as a client. Clients must be registered before they can post gigs or submit reviews.

| Parameter | Type | Description |
|---|---|---|
| display-name | string-ascii 64 | Human-readable name for the client profile |

Returns: `(ok principal)`

---

#### `update-freelancer-name`

```clarity
(update-freelancer-name (display-name (string-ascii 64)))
```

Updates the display name on an existing freelancer profile.

| Parameter | Type | Description |
|---|---|---|
| display-name | string-ascii 64 | New display name |

Returns: `(ok true)`

---

#### `update-client-name`

```clarity
(update-client-name (display-name (string-ascii 64)))
```

Updates the display name on an existing client profile.

| Parameter | Type | Description |
|---|---|---|
| display-name | string-ascii 64 | New display name |

Returns: `(ok true)`

---

### Gig Lifecycle Functions

#### `post-gig`

```clarity
(post-gig (freelancer principal) (title (string-ascii 128)) (description (string-ascii 256)) (deadline-blocks uint))
```

A registered client creates a gig and assigns it to a specific freelancer. The deadline is computed as the current block height plus `deadline-blocks`. The client and freelancer must be different principals.

| Parameter | Type | Description |
|---|---|---|
| freelancer | principal | Address of the assigned freelancer |
| title | string-ascii 128 | Short title describing the work |
| description | string-ascii 256 | Detailed description of deliverables |
| deadline-blocks | uint | Number of blocks from now until the deadline |

Returns: `(ok uint)` where the uint is the newly assigned gig ID.

---

#### `accept-gig`

```clarity
(accept-gig (gig-id uint))
```

The assigned freelancer accepts an open gig, moving its status to IN-PROGRESS. The gig deadline must not have passed at the time of acceptance.

| Parameter | Type | Description |
|---|---|---|
| gig-id | uint | ID of the gig to accept |

Returns: `(ok true)`

---

#### `complete-gig`

```clarity
(complete-gig (gig-id uint))
```

The freelancer marks an in-progress gig as completed. The current block height is recorded as `completed-at` and is used to compute the adherence score at review time.

| Parameter | Type | Description |
|---|---|---|
| gig-id | uint | ID of the gig to mark complete |

Returns: `(ok true)`

---

#### `cancel-gig`

```clarity
(cancel-gig (gig-id uint))
```

The client cancels a gig that is in OPEN or IN-PROGRESS status. The freelancer's `cancelled-gigs` counter is incremented.

| Parameter | Type | Description |
|---|---|---|
| gig-id | uint | ID of the gig to cancel |

Returns: `(ok true)`

---

#### `raise-dispute`

```clarity
(raise-dispute (gig-id uint) (reason (string-ascii 128)))
```

The client raises a dispute on a completed gig. Disputes must be raised within 144 blocks of the `completed-at` block. The gig status moves to DISPUTED and the freelancer's `disputed-gigs` counter is incremented.

| Parameter | Type | Description |
|---|---|---|
| gig-id | uint | ID of the completed gig to dispute |
| reason | string-ascii 128 | Description of the dispute |

Returns: `(ok true)`

---

#### `resolve-dispute`

```clarity
(resolve-dispute (gig-id uint) (resolved bool))
```

A whitelisted arbitrator resolves a disputed gig. If `resolved` is `true`, the freelancer is vindicated and the gig reverts to COMPLETED status with no penalty. If `resolved` is `false`, the gig is marked CANCELLED and an automatic penalty review (quality: 1, reliability: 1, computed adherence) is recorded against the freelancer, immediately affecting their composite score.

| Parameter | Type | Description |
|---|---|---|
| gig-id | uint | ID of the disputed gig |
| resolved | bool | true to vindicate the freelancer, false to uphold the dispute |

Returns: `(ok true)` when freelancer is vindicated, `(ok false)` when dispute is upheld.

---

### Review Functions

#### `submit-review`

```clarity
(submit-review (gig-id uint) (quality-score uint) (reliability-score uint) (comment (string-ascii 256)))
```

The client submits a review for a completed gig. Only one review is permitted per gig. The adherence score is computed automatically from the gig's deadline and completion block heights. All three component scores are aggregated into the freelancer's running totals and the composite credential is recalculated.

| Parameter | Type | Description |
|---|---|---|
| gig-id | uint | ID of the completed gig to review |
| quality-score | uint | Quality of the deliverable, 1-10 |
| reliability-score | uint | Communication and professionalism, 1-10 |
| comment | string-ascii 256 | Written feedback |

Returns: `(ok uint)` where the uint is the composite score for this review (0-1000).

---

### Read-Only Functions

#### `get-reputation-credential`

```clarity
(get-reputation-credential (freelancer principal))
```

Returns the full portable reputation credential for a freelancer. This is the primary endpoint for external consumers. The `composite-score` field is on a 0-1000 scale; divide by 100 for the 0.00-10.00 display value.

| Parameter | Type | Description |
|---|---|---|
| freelancer | principal | Address of the freelancer |

Returns:
```clarity
(ok {
  version:         uint,
  freelancer:      principal,
  display-name:    string-ascii,
  composite-score: uint,
  avg-quality:     uint,
  avg-reliability: uint,
  avg-adherence:   uint,
  review-count:    uint,
  completed-gigs:  uint,
  disputed-gigs:   uint,
  cancelled-gigs:  uint,
  registered-at:   uint,
  last-updated:    uint,
  is-active:       bool
})
```

---

#### `get-freelancer`

```clarity
(get-freelancer (freelancer principal))
```

Returns the raw freelancer map entry, including all aggregate point totals. Returns `none` if not registered.

---

#### `get-client`

```clarity
(get-client (client principal))
```

Returns the raw client map entry. Returns `none` if not registered.

---

#### `get-gig`

```clarity
(get-gig (gig-id uint))
```

Returns full gig details for a given ID. Returns `none` if the gig does not exist.

---

#### `get-review`

```clarity
(get-review (gig-id uint))
```

Returns the review record for a gig, including all component scores and the computed composite. Returns `none` if no review has been submitted.

---

#### `get-freelancer-gig-at`

```clarity
(get-freelancer-gig-at (freelancer principal) (slot uint))
```

Returns the gig ID stored at a specific index slot in a freelancer's gig history. Use with `get-freelancer-gig-count` to paginate.

---

#### `get-freelancer-gig-count`

```clarity
(get-freelancer-gig-count (freelancer principal))
```

Returns the total number of gigs indexed for a freelancer as `{ count: uint }`.

---

#### `get-client-gig-at`

```clarity
(get-client-gig-at (client principal) (slot uint))
```

Returns the gig ID stored at a specific index slot in a client's gig history.

---

#### `get-client-gig-count`

```clarity
(get-client-gig-count (client principal))
```

Returns the total number of gigs indexed for a client as `{ count: uint }`.

---

#### `is-registered-freelancer`

```clarity
(is-registered-freelancer (principal principal))
```

Returns `true` if the principal has a freelancer profile, `false` otherwise.

---

#### `is-registered-client`

```clarity
(is-registered-client (principal principal))
```

Returns `true` if the principal has a client profile, `false` otherwise.

---

#### `get-stats`

```clarity
(get-stats)
```

Returns global contract statistics.

```clarity
{
  total-freelancers: uint,
  total-reviews:     uint,
  total-gigs:        uint,
  is-paused:         bool,
  current-block:     uint
}
```

---

#### `preview-adherence-score`

```clarity
(preview-adherence-score (gig-id uint))
```

Computes and returns the adherence score that would be recorded if the gig were completed at the current block height. Useful for UI warnings as a deadline approaches.

| Parameter | Type | Description |
|---|---|---|
| gig-id | uint | ID of the gig to preview |

Returns: `(ok uint)`

---

#### `preview-composite-score`

```clarity
(preview-composite-score (quality uint) (reliability uint) (adherence uint))
```

Computes and returns the composite score for a hypothetical set of component scores without writing any state. All three inputs must be in the 1-10 range.

| Parameter | Type | Description |
|---|---|---|
| quality | uint | Hypothetical quality score, 1-10 |
| reliability | uint | Hypothetical reliability score, 1-10 |
| adherence | uint | Hypothetical adherence score, 1-10 |

Returns: `(ok uint)`

---

## Data Structures

### Gig Status Codes

| Constant | Value | Meaning |
|---|---|---|
| STATUS-OPEN | u1 | Gig posted, awaiting freelancer acceptance |
| STATUS-IN-PROGRESS | u2 | Freelancer has accepted and work is underway |
| STATUS-COMPLETED | u3 | Freelancer marked the work as done |
| STATUS-DISPUTED | u4 | Client raised a dispute after completion |
| STATUS-CANCELLED | u5 | Gig was cancelled by client or arbitrator ruling |

### Credential Version

The `CREDENTIAL-VERSION` constant (currently `u1`) is embedded in every reputation credential response. Downstream consumers can use this field to handle future schema migrations.

---

## Installation

GigMark uses [Clarinet](https://github.com/hirosystems/clarinet) for local development, testing, and deployment.

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet/releases) v2.0.0 or later
- [Node.js](https://nodejs.org/) v18 or later (optional, for JavaScript test helpers)
- Git

### Setup

1. Clone the repository.

```bash
git clone https://github.com/your-org/gigmark.git
cd gigmark
```

2. Install Clarinet by following the [official installation guide](https://docs.hiro.so/clarinet/getting-started).

3. Verify the installation.

```bash
clarinet --version
```

4. Check that the contract loads without errors.

```bash
clarinet check
```

A successful check produces no output. Any syntax or type errors are printed with file and line references.

---

## Running Tests

Run the full test suite with:

```bash
clarinet test
```

To run a single test file:

```bash
clarinet test tests/gigmark_test.ts
```

To open the interactive REPL with the contract pre-loaded:

```bash
clarinet console
```

Inside the console you can call functions directly. Example session:

```
>> (contract-call? .gigmark register-freelancer "alice")
(ok ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM)

>> (contract-call? .gigmark register-client "bob")
(ok ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG)

>> (contract-call? .gigmark get-stats)
{current-block: u1, is-paused: false, total-freelancers: u1, total-gigs: u0, total-reviews: u0}
```

---

## Deployment

### Testnet

1. Configure your deployer wallet in `settings/Testnet.toml`. Add your mnemonic under `[accounts.deployer]`.

2. Deploy to the Stacks testnet.

```bash
clarinet deployments apply --testnet
```

3. Verify the deployment by querying the contract on the [Stacks Explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet

1. Configure your mainnet deployer wallet in `settings/Mainnet.toml`.

2. Perform a dry run to review the deployment plan and estimated fees.

```bash
clarinet deployments generate --mainnet
```

3. Apply the deployment.

```bash
clarinet deployments apply --mainnet
```

4. Confirm the transaction on the [Stacks Explorer](https://explorer.hiro.so/).

### Post-Deployment Steps

After the contract is live, perform the following administrative steps:

1. **Add arbitrators.** Call `set-arbitrator` with each trusted arbitrator address.

```clarity
(contract-call? .gigmark set-arbitrator 'SP... true)
```

2. **Verify the pause state.** Confirm `is-paused` is `false` in the `get-stats` response before directing users to the contract.

3. **Register your first accounts.** Have initial freelancers and clients register their profiles to confirm the registration flow is working correctly.

---

## License

MIT