;; GigMark - Freelancer Reputation Credential Contract
;; Scores freelancer delivery reliability, work quality, and deadline adherence
;; into a portable on-chain reputation credential.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-ALREADY-REGISTERED   (err u101))
(define-constant ERR-NOT-REGISTERED       (err u102))
(define-constant ERR-GIG-NOT-FOUND        (err u103))
(define-constant ERR-GIG-ALREADY-EXISTS   (err u104))
(define-constant ERR-INVALID-STATUS       (err u105))
(define-constant ERR-ALREADY-REVIEWED     (err u106))
(define-constant ERR-INVALID-SCORE        (err u107))
(define-constant ERR-NOT-CLIENT           (err u108))
(define-constant ERR-NOT-FREELANCER       (err u109))
(define-constant ERR-GIG-NOT-COMPLETED    (err u110))
(define-constant ERR-DEADLINE-PASSED      (err u111))
(define-constant ERR-DEADLINE-NOT-PASSED  (err u112))
(define-constant ERR-SELF-REVIEW          (err u113))
(define-constant ERR-CONTRACT-PAUSED      (err u114))

;; Gig status codes
(define-constant STATUS-OPEN        u1)
(define-constant STATUS-IN-PROGRESS u2)
(define-constant STATUS-COMPLETED   u3)
(define-constant STATUS-DISPUTED    u4)
(define-constant STATUS-CANCELLED   u5)

;; Score bounds (1-10 inclusive)
(define-constant SCORE-MIN u1)
(define-constant SCORE-MAX u10)

;; Deadline adherence tiers (in blocks)
;; On-time bonus  : delivered before or at deadline
;; Grace window   : up to 144 blocks (~1 day) after deadline -> slight penalty
;; Late penalty   : beyond grace window
(define-constant GRACE-WINDOW-BLOCKS u144)

;; Reputation credential version
(define-constant CREDENTIAL-VERSION u1)

;; ---------------------------------------------------------------------------
;; Data Variables
;; ---------------------------------------------------------------------------

(define-data-var contract-paused bool false)
(define-data-var gig-nonce uint u0)
(define-data-var total-freelancers uint u0)
(define-data-var total-reviews uint u0)

;; ---------------------------------------------------------------------------
;; Data Maps
;; ---------------------------------------------------------------------------

;; Freelancer profile
(define-map freelancers
  { freelancer: principal }
  {
    display-name:         (string-ascii 64),
    registered-at:        uint,          ;; block height
    is-active:            bool,
    ;; Aggregate score components (scaled x100 to avoid decimals)
    total-quality-pts:    uint,          ;; sum of all quality scores x100
    total-reliability-pts:uint,          ;; sum of all reliability scores x100
    total-adherence-pts:  uint,          ;; sum of all adherence scores x100
    review-count:         uint,
    completed-gigs:       uint,
    disputed-gigs:        uint,
    cancelled-gigs:       uint,
    ;; Overall composite score (0-1000, representing 0.00-10.00)
    composite-score:      uint,
    last-updated:         uint           ;; block height
  }
)

;; Client profile
(define-map clients
  { client: principal }
  {
    display-name:   (string-ascii 64),
    registered-at:  uint,
    is-active:      bool,
    total-gigs:     uint,
    total-reviews:  uint
  }
)

;; Gig/job record
(define-map gigs
  { gig-id: uint }
  {
    client:          principal,
    freelancer:      principal,
    title:           (string-ascii 128),
    description:     (string-ascii 256),
    deadline-block:  uint,        ;; absolute block height deadline
    created-at:      uint,
    started-at:      uint,        ;; block when freelancer accepted
    completed-at:    uint,        ;; block when marked complete
    status:          uint,
    dispute-reason:  (string-ascii 128)
  }
)

;; Review record (one per gig, submitted by client after completion)
(define-map reviews
  { gig-id: uint }
  {
    reviewer:           principal,
    freelancer:         principal,
    submitted-at:       uint,
    ;; Raw scores 1-10
    quality-score:      uint,
    reliability-score:  uint,
    ;; Adherence score is computed automatically from deadline data
    adherence-score:    uint,
    comment:            (string-ascii 256),
    ;; Computed composite for this review (0-1000)
    review-composite:   uint
  }
)

;; Lookup: freelancer -> list of gig ids (up to 500 gigs tracked)
(define-map freelancer-gig-index
  { freelancer: principal, slot: uint }
  { gig-id: uint }
)

(define-map freelancer-gig-count
  { freelancer: principal }
  { count: uint }
)

;; Lookup: client -> list of gig ids (up to 500 gigs tracked)
(define-map client-gig-index
  { client: principal, slot: uint }
  { gig-id: uint }
)

(define-map client-gig-count
  { client: principal }
  { count: uint }
)

;; Admin: whitelisted arbitrators who can resolve disputes
(define-map arbitrators
  { arbitrator: principal }
  { is-active: bool }
)

;; ---------------------------------------------------------------------------
;; Private Helpers
;; ---------------------------------------------------------------------------

(define-private (is-paused)
  (var-get contract-paused)
)

(define-private (is-owner (caller principal))
  (is-eq caller CONTRACT-OWNER)
)

(define-private (is-arbitrator (caller principal))
  (match (map-get? arbitrators { arbitrator: caller })
    entry (get is-active entry)
    false
  )
)

(define-private (valid-score (s uint))
  (and (>= s SCORE-MIN) (<= s SCORE-MAX))
)

;; Compute adherence score (1-10) based on deadline and completion block.
;; 10 -> delivered on time
;;  7 -> delivered within grace window
;;  4 -> delivered late (beyond grace window)
;;  1 -> not delivered / disputed
(define-private (compute-adherence-score (deadline-block uint) (completed-at uint) (status uint))
  (if (is-eq status STATUS-COMPLETED)
    (if (<= completed-at deadline-block)
      u10  ;; on time
      (if (<= completed-at (+ deadline-block GRACE-WINDOW-BLOCKS))
        u7   ;; within grace window
        u4   ;; late
      )
    )
    u1  ;; not completed normally
  )
)

;; Compute composite score (0-1000) from three component scores (each 1-10).
;; Weights: quality 40%, reliability 35%, adherence 25%
;; composite = (quality*40 + reliability*35 + adherence*25)
(define-private (compute-composite (quality uint) (reliability uint) (adherence uint))
  (+ (+ (* quality u40) (* reliability u35)) (* adherence u25))
)

;; Recalculate freelancer composite score from aggregate totals.
;; Returns updated composite (0-1000).
(define-private (recalc-composite (freelancer principal))
  (match (map-get? freelancers { freelancer: freelancer })
    profile
      (let
        (
          (n (get review-count profile))
        )
        (if (is-eq n u0)
          u0
          (let
            (
              (avg-q  (/ (get total-quality-pts    profile) n))
              (avg-r  (/ (get total-reliability-pts profile) n))
              (avg-a  (/ (get total-adherence-pts   profile) n))
            )
            (compute-composite avg-q avg-r avg-a)
          )
        )
      )
    u0
  )
)

(define-private (append-freelancer-gig (freelancer principal) (gig-id uint))
  (let
    (
      (count-data (default-to { count: u0 }
                    (map-get? freelancer-gig-count { freelancer: freelancer })))
      (slot (get count count-data))
    )
    (map-set freelancer-gig-index { freelancer: freelancer, slot: slot } { gig-id: gig-id })
    (map-set freelancer-gig-count  { freelancer: freelancer } { count: (+ slot u1) })
  )
)

(define-private (append-client-gig (client principal) (gig-id uint))
  (let
    (
      (count-data (default-to { count: u0 }
                    (map-get? client-gig-count { client: client })))
      (slot (get count count-data))
    )
    (map-set client-gig-index { client: client, slot: slot } { gig-id: gig-id })
    (map-set client-gig-count  { client: client } { count: (+ slot u1) })
  )
)

;; ---------------------------------------------------------------------------
;; Admin Functions
;; ---------------------------------------------------------------------------

;; Pause or unpause the contract
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-owner tx-sender) ERR-NOT-AUTHORIZED)
    (var-set contract-paused paused)
    (ok paused)
  )
)

;; Add or remove an arbitrator
(define-public (set-arbitrator (arbitrator principal) (active bool))
  (begin
    (asserts! (is-owner tx-sender) ERR-NOT-AUTHORIZED)
    (map-set arbitrators { arbitrator: arbitrator } { is-active: active })
    (ok active)
  )
)

;; ---------------------------------------------------------------------------
;; Registration
;; ---------------------------------------------------------------------------

;; Register as a freelancer
(define-public (register-freelancer (display-name (string-ascii 64)))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (is-none (map-get? freelancers { freelancer: tx-sender })) ERR-ALREADY-REGISTERED)
    (map-set freelancers
      { freelancer: tx-sender }
      {
        display-name:          display-name,
        registered-at:         stacks-block-height,
        is-active:             true,
        total-quality-pts:     u0,
        total-reliability-pts: u0,
        total-adherence-pts:   u0,
        review-count:          u0,
        completed-gigs:        u0,
        disputed-gigs:         u0,
        cancelled-gigs:        u0,
        composite-score:       u0,
        last-updated:          stacks-block-height
      }
    )
    (var-set total-freelancers (+ (var-get total-freelancers) u1))
    (ok tx-sender)
  )
)

;; Register as a client
(define-public (register-client (display-name (string-ascii 64)))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (is-none (map-get? clients { client: tx-sender })) ERR-ALREADY-REGISTERED)
    (map-set clients
      { client: tx-sender }
      {
        display-name:  display-name,
        registered-at: stacks-block-height,
        is-active:     true,
        total-gigs:    u0,
        total-reviews: u0
      }
    )
    (ok tx-sender)
  )
)

;; Update freelancer display name
(define-public (update-freelancer-name (display-name (string-ascii 64)))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (match (map-get? freelancers { freelancer: tx-sender })
      profile
        (begin
          (map-set freelancers
            { freelancer: tx-sender }
            (merge profile { display-name: display-name, last-updated: stacks-block-height })
          )
          (ok true)
        )
      ERR-NOT-REGISTERED
    )
  )
)

;; Update client display name
(define-public (update-client-name (display-name (string-ascii 64)))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (match (map-get? clients { client: tx-sender })
      profile
        (begin
          (map-set clients
            { client: tx-sender }
            (merge profile { display-name: display-name })
          )
          (ok true)
        )
      ERR-NOT-REGISTERED
    )
  )
)

;; ---------------------------------------------------------------------------
;; Gig Lifecycle
;; ---------------------------------------------------------------------------

;; Client posts a gig and assigns it to a specific freelancer.
;; deadline-blocks-from-now: number of blocks from now until deadline.
(define-public (post-gig
    (freelancer      principal)
    (title           (string-ascii 128))
    (description     (string-ascii 256))
    (deadline-blocks uint))
  (let
    (
      (gig-id (+ (var-get gig-nonce) u1))
      (deadline-block (+ stacks-block-height deadline-blocks))
    )
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (is-some (map-get? clients    { client:      tx-sender  })) ERR-NOT-REGISTERED)
    (asserts! (is-some (map-get? freelancers { freelancer: freelancer })) ERR-NOT-REGISTERED)
    (asserts! (not (is-eq tx-sender freelancer)) ERR-SELF-REVIEW)
    (map-set gigs
      { gig-id: gig-id }
      {
        client:         tx-sender,
        freelancer:     freelancer,
        title:          title,
        description:    description,
        deadline-block: deadline-block,
        created-at:     stacks-block-height,
        started-at:     u0,
        completed-at:   u0,
        status:         STATUS-OPEN,
        dispute-reason: ""
      }
    )
    (var-set gig-nonce gig-id)
    ;; Update index maps
    (append-freelancer-gig freelancer gig-id)
    (append-client-gig tx-sender gig-id)
    ;; Increment client gig count
    (match (map-get? clients { client: tx-sender })
      c (map-set clients { client: tx-sender } (merge c { total-gigs: (+ (get total-gigs c) u1) }))
      false
    )
    (ok gig-id)
  )
)

;; Freelancer accepts the gig (moves to IN-PROGRESS)
(define-public (accept-gig (gig-id uint))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (match (map-get? gigs { gig-id: gig-id })
      gig
        (begin
          (asserts! (is-eq tx-sender (get freelancer gig)) ERR-NOT-FREELANCER)
          (asserts! (is-eq (get status gig) STATUS-OPEN)   ERR-INVALID-STATUS)
          (asserts! (< stacks-block-height (get deadline-block gig)) ERR-DEADLINE-PASSED)
          (map-set gigs
            { gig-id: gig-id }
            (merge gig { status: STATUS-IN-PROGRESS, started-at: stacks-block-height })
          )
          (ok true)
        )
      ERR-GIG-NOT-FOUND
    )
  )
)

;; Freelancer marks gig as completed
(define-public (complete-gig (gig-id uint))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (match (map-get? gigs { gig-id: gig-id })
      gig
        (begin
          (asserts! (is-eq tx-sender (get freelancer gig)) ERR-NOT-FREELANCER)
          (asserts! (is-eq (get status gig) STATUS-IN-PROGRESS) ERR-INVALID-STATUS)
          (map-set gigs
            { gig-id: gig-id }
            (merge gig { status: STATUS-COMPLETED, completed-at: stacks-block-height })
          )
          ;; Increment freelancer completed-gigs counter
          (match (map-get? freelancers { freelancer: tx-sender })
            f (map-set freelancers
                { freelancer: tx-sender }
                (merge f {
                  completed-gigs: (+ (get completed-gigs f) u1),
                  last-updated:   stacks-block-height
                }))
            false
          )
          (ok true)
        )
      ERR-GIG-NOT-FOUND
    )
  )
)

;; Client cancels an OPEN or IN-PROGRESS gig
(define-public (cancel-gig (gig-id uint))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (match (map-get? gigs { gig-id: gig-id })
      gig
        (begin
          (asserts! (is-eq tx-sender (get client gig)) ERR-NOT-CLIENT)
          (asserts!
            (or (is-eq (get status gig) STATUS-OPEN)
                (is-eq (get status gig) STATUS-IN-PROGRESS))
            ERR-INVALID-STATUS)
          (map-set gigs
            { gig-id: gig-id }
            (merge gig { status: STATUS-CANCELLED })
          )
          ;; Increment freelancer cancelled-gigs counter
          (match (map-get? freelancers { freelancer: (get freelancer gig) })
            f (map-set freelancers
                { freelancer: (get freelancer gig) }
                (merge f {
                  cancelled-gigs: (+ (get cancelled-gigs f) u1),
                  last-updated:   stacks-block-height
                }))
            false
          )
          (ok true)
        )
      ERR-GIG-NOT-FOUND
    )
  )
)

;; Client raises a dispute on a COMPLETED gig (within grace window after completion)
(define-public (raise-dispute (gig-id uint) (reason (string-ascii 128)))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (match (map-get? gigs { gig-id: gig-id })
      gig
        (begin
          (asserts! (is-eq tx-sender (get client gig)) ERR-NOT-CLIENT)
          (asserts! (is-eq (get status gig) STATUS-COMPLETED) ERR-INVALID-STATUS)
          ;; Must raise within grace window after completion
          (asserts!
            (<= stacks-block-height (+ (get completed-at gig) GRACE-WINDOW-BLOCKS))
            ERR-DEADLINE-PASSED)
          (map-set gigs
            { gig-id: gig-id }
            (merge gig { status: STATUS-DISPUTED, dispute-reason: reason })
          )
          ;; Increment freelancer disputed-gigs counter
          (match (map-get? freelancers { freelancer: (get freelancer gig) })
            f (map-set freelancers
                { freelancer: (get freelancer gig) }
                (merge f {
                  disputed-gigs: (+ (get disputed-gigs f) u1),
                  last-updated:  stacks-block-height
                }))
            false
          )
          (ok true)
        )
      ERR-GIG-NOT-FOUND
    )
  )
)

;; Arbitrator resolves a dispute: resolved = true means freelancer is cleared
;;   (status reverts to COMPLETED and a low-score review is auto-recorded if resolved=false)
(define-public (resolve-dispute (gig-id uint) (resolved bool))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (is-arbitrator tx-sender) ERR-NOT-AUTHORIZED)
    (match (map-get? gigs { gig-id: gig-id })
      gig
        (begin
          (asserts! (is-eq (get status gig) STATUS-DISPUTED) ERR-INVALID-STATUS)
          (if resolved
            ;; Freelancer vindicated - restore to COMPLETED
            (begin
              (map-set gigs { gig-id: gig-id } (merge gig { status: STATUS-COMPLETED }))
              (ok true)
            )
            ;; Dispute upheld - mark cancelled and apply penalty review
            (begin
              (map-set gigs { gig-id: gig-id } (merge gig { status: STATUS-CANCELLED }))
              ;; Apply a penalty review (quality:1, reliability:1, adherence computed)
              (let
                (
                  (adherence (compute-adherence-score
                                (get deadline-block gig)
                                (get completed-at gig)
                                STATUS-COMPLETED))
                  (composite (compute-composite u1 u1 adherence))
                  (fl        (get freelancer gig))
                )
                (map-set reviews
                  { gig-id: gig-id }
                  {
                    reviewer:          tx-sender,
                    freelancer:        fl,
                    submitted-at:      stacks-block-height,
                    quality-score:     u1,
                    reliability-score: u1,
                    adherence-score:   adherence,
                    comment:           "Dispute resolved against freelancer.",
                    review-composite:  composite
                  }
                )
                (match (map-get? freelancers { freelancer: fl })
                  f
                    (let
                      (
                        (new-q (+ (get total-quality-pts    f) u1))
                        (new-r (+ (get total-reliability-pts f) u1))
                        (new-a (+ (get total-adherence-pts   f) adherence))
                        (new-n (+ (get review-count          f) u1))
                      )
                      (let
                        (
                          (new-composite
                            (compute-composite
                              (/ new-q new-n)
                              (/ new-r new-n)
                              (/ new-a new-n)))
                        )
                        (map-set freelancers
                          { freelancer: fl }
                          (merge f {
                            total-quality-pts:     new-q,
                            total-reliability-pts: new-r,
                            total-adherence-pts:   new-a,
                            review-count:          new-n,
                            composite-score:       new-composite,
                            last-updated:          stacks-block-height
                          })
                        )
                      )
                      (var-set total-reviews (+ (var-get total-reviews) u1))
                    )
                  false
                )
                (ok false)
              )
            )
          )
        )
      ERR-GIG-NOT-FOUND
    )
  )
)

;; ---------------------------------------------------------------------------
;; Review Submission
;; ---------------------------------------------------------------------------

;; Client submits a review for a completed gig.
;; quality-score    : 1-10 - overall quality of deliverable
;; reliability-score: 1-10 - communication and professionalism
;; Adherence score is computed automatically from deadline data.
(define-public (submit-review
    (gig-id          uint)
    (quality-score   uint)
    (reliability-score uint)
    (comment         (string-ascii 256)))
  (begin
    (asserts! (not (is-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (valid-score quality-score)    ERR-INVALID-SCORE)
    (asserts! (valid-score reliability-score) ERR-INVALID-SCORE)
    (asserts! (is-none (map-get? reviews { gig-id: gig-id })) ERR-ALREADY-REVIEWED)
    (match (map-get? gigs { gig-id: gig-id })
      gig
        (begin
          (asserts! (is-eq tx-sender (get client gig))          ERR-NOT-CLIENT)
          (asserts! (is-eq (get status gig) STATUS-COMPLETED)   ERR-GIG-NOT-COMPLETED)
          (let
            (
              (fl        (get freelancer gig))
              (adherence (compute-adherence-score
                            (get deadline-block gig)
                            (get completed-at gig)
                            (get status gig)))
              (composite (compute-composite quality-score reliability-score adherence))
            )
            (map-set reviews
              { gig-id: gig-id }
              {
                reviewer:          tx-sender,
                freelancer:        fl,
                submitted-at:      stacks-block-height,
                quality-score:     quality-score,
                reliability-score: reliability-score,
                adherence-score:   adherence,
                comment:           comment,
                review-composite:  composite
              }
            )
            ;; Update freelancer aggregate reputation
            (match (map-get? freelancers { freelancer: fl })
              f
                (let
                  (
                    (new-q (+ (get total-quality-pts    f) quality-score))
                    (new-r (+ (get total-reliability-pts f) reliability-score))
                    (new-a (+ (get total-adherence-pts   f) adherence))
                    (new-n (+ (get review-count          f) u1))
                  )
                  (let
                    (
                      (new-composite
                        (compute-composite
                          (/ new-q new-n)
                          (/ new-r new-n)
                          (/ new-a new-n)))
                    )
                    (map-set freelancers
                      { freelancer: fl }
                      (merge f {
                        total-quality-pts:     new-q,
                        total-reliability-pts: new-r,
                        total-adherence-pts:   new-a,
                        review-count:          new-n,
                        composite-score:       new-composite,
                        last-updated:          stacks-block-height
                      })
                    )
                  )
                  ;; Increment client review counter
                  (match (map-get? clients { client: tx-sender })
                    c (map-set clients
                        { client: tx-sender }
                        (merge c { total-reviews: (+ (get total-reviews c) u1) }))
                    false
                  )
                  (var-set total-reviews (+ (var-get total-reviews) u1))
                  (ok composite)
                )
              ERR-NOT-REGISTERED
            )
          )
        )
      ERR-GIG-NOT-FOUND
    )
  )
)

;; ---------------------------------------------------------------------------
;; Reputation Credential Read-Only Functions
;; ---------------------------------------------------------------------------

;; Get full reputation credential for a freelancer.
;; composite-score is 0-1000 (divide by 100 to get 0.00-10.00).
;; avg-quality, avg-reliability, avg-adherence are 1-10 (raw averages).
(define-read-only (get-reputation-credential (freelancer principal))
  (match (map-get? freelancers { freelancer: freelancer })
    f
      (let
        (
          (n (get review-count f))
        )
        (if (is-eq n u0)
          (ok {
            version:          CREDENTIAL-VERSION,
            freelancer:       freelancer,
            display-name:     (get display-name f),
            composite-score:  u0,
            avg-quality:      u0,
            avg-reliability:  u0,
            avg-adherence:    u0,
            review-count:     u0,
            completed-gigs:   (get completed-gigs f),
            disputed-gigs:    (get disputed-gigs  f),
            cancelled-gigs:   (get cancelled-gigs f),
            registered-at:    (get registered-at  f),
            last-updated:     (get last-updated   f),
            is-active:        (get is-active      f)
          })
          (ok {
            version:          CREDENTIAL-VERSION,
            freelancer:       freelancer,
            display-name:     (get display-name f),
            composite-score:  (get composite-score f),
            avg-quality:      (/ (get total-quality-pts    f) n),
            avg-reliability:  (/ (get total-reliability-pts f) n),
            avg-adherence:    (/ (get total-adherence-pts   f) n),
            review-count:     n,
            completed-gigs:   (get completed-gigs f),
            disputed-gigs:    (get disputed-gigs  f),
            cancelled-gigs:   (get cancelled-gigs f),
            registered-at:    (get registered-at  f),
            last-updated:     (get last-updated   f),
            is-active:        (get is-active      f)
          })
        )
      )
    ERR-NOT-REGISTERED
  )
)

;; Get raw freelancer profile
(define-read-only (get-freelancer (freelancer principal))
  (map-get? freelancers { freelancer: freelancer })
)

;; Get raw client profile
(define-read-only (get-client (client principal))
  (map-get? clients { client: client })
)

;; Get gig details
(define-read-only (get-gig (gig-id uint))
  (map-get? gigs { gig-id: gig-id })
)

;; Get review for a gig
(define-read-only (get-review (gig-id uint))
  (map-get? reviews { gig-id: gig-id })
)

;; Get gig-id from freelancer's index slot
(define-read-only (get-freelancer-gig-at (freelancer principal) (slot uint))
  (map-get? freelancer-gig-index { freelancer: freelancer, slot: slot })
)

;; Get number of gigs in freelancer's index
(define-read-only (get-freelancer-gig-count (freelancer principal))
  (default-to { count: u0 } (map-get? freelancer-gig-count { freelancer: freelancer }))
)

;; Get gig-id from client's index slot
(define-read-only (get-client-gig-at (client principal) (slot uint))
  (map-get? client-gig-index { client: client, slot: slot })
)

;; Get number of gigs in client's index
(define-read-only (get-client-gig-count (client principal))
  (default-to { count: u0 } (map-get? client-gig-count { client: client }))
)

;; Check if a principal is a registered freelancer
(define-read-only (is-registered-freelancer (principal principal))
  (is-some (map-get? freelancers { freelancer: principal }))
)

;; Check if a principal is a registered client
(define-read-only (is-registered-client (principal principal))
  (is-some (map-get? clients { client: principal }))
)

;; Get global contract statistics
(define-read-only (get-stats)
  {
    total-freelancers: (var-get total-freelancers),
    total-reviews:     (var-get total-reviews),
    total-gigs:        (var-get gig-nonce),
    is-paused:         (var-get contract-paused),
    current-block:     stacks-block-height
  }
)

;; Compute what adherence score would be for a hypothetical completion now
(define-read-only (preview-adherence-score (gig-id uint))
  (match (map-get? gigs { gig-id: gig-id })
    gig
      (ok (compute-adherence-score
            (get deadline-block gig)
            stacks-block-height
            STATUS-COMPLETED))
    ERR-GIG-NOT-FOUND
  )
)

;; Preview composite score for given inputs (useful for UI)
(define-read-only (preview-composite-score
    (quality     uint)
    (reliability uint)
    (adherence   uint))
  (if (and (valid-score quality) (valid-score reliability) (valid-score adherence))
    (ok (compute-composite quality reliability adherence))
    ERR-INVALID-SCORE
  )
)
