;; title: roaming-settlement-hub
;; version: 1.0.0
;; summary: Automates inter-carrier roaming settlements
;; description: Records roaming usage, calculates charges, nets payments, and handles dispute resolution

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-not-authorized (err u100))
(define-constant err-invalid-amount (err u101))
(define-constant err-carrier-not-found (err u102))
(define-constant err-session-not-found (err u103))
(define-constant err-already-settled (err u104))
(define-constant err-dispute-not-found (err u105))
(define-constant err-invalid-status (err u106))

;; Rate constants (per minute for voice, per MB for data)
(define-constant voice-rate-per-minute u50)
(define-constant data-rate-per-mb u10)
(define-constant sms-rate-per-message u5)

;; data vars
(define-data-var carrier-id-nonce uint u0)
(define-data-var session-id-nonce uint u0)
(define-data-var settlement-id-nonce uint u0)
(define-data-var dispute-id-nonce uint u0)
(define-data-var total-roaming-charges uint u0)

;; data maps
(define-map carriers
  principal
  {
    carrier-id: uint,
    name: (string-ascii 100),
    country-code: (string-ascii 10),
    registered-at: uint,
    active: bool,
    total-charges-owed: uint,
    total-charges-due: uint
  }
)

(define-map roaming-sessions
  uint
  {
    subscriber-id: (string-ascii 50),
    home-carrier: principal,
    visiting-carrier: principal,
    session-start: uint,
    session-end: uint,
    voice-minutes: uint,
    data-mb: uint,
    sms-count: uint,
    total-charge: uint,
    settled: bool
  }
)

(define-map settlements
  uint
  {
    from-carrier: principal,
    to-carrier: principal,
    period-start: uint,
    period-end: uint,
    total-sessions: uint,
    gross-amount: uint,
    net-amount: uint,
    settled-at: uint,
    status: (string-ascii 20)
  }
)

(define-map disputes
  uint
  {
    settlement-id: uint,
    raised-by: principal,
    reason: (string-ascii 300),
    disputed-amount: uint,
    raised-at: uint,
    resolved: bool,
    resolution: (string-ascii 300)
  }
)

(define-map bilateral-balances
  { carrier-a: principal, carrier-b: principal }
  int
)

;; public functions

;; Register a new carrier
(define-public (register-carrier
    (name (string-ascii 100))
    (country-code (string-ascii 10)))
  (let
    (
      (new-carrier-id (+ (var-get carrier-id-nonce) u1))
    )
    (map-set carriers tx-sender
      {
        carrier-id: new-carrier-id,
        name: name,
        country-code: country-code,
        registered-at: stacks-block-height,
        active: true,
        total-charges-owed: u0,
        total-charges-due: u0
      }
    )
    (var-set carrier-id-nonce new-carrier-id)
    (ok new-carrier-id)
  )
)

;; Record a roaming session
(define-public (record-session
    (subscriber-id (string-ascii 50))
    (home-carrier principal)
    (visiting-carrier principal)
    (voice-minutes uint)
    (data-mb uint)
    (sms-count uint))
  (let
    (
      (new-session-id (+ (var-get session-id-nonce) u1))
      (home-data (unwrap! (map-get? carriers home-carrier) err-carrier-not-found))
      (visiting-data (unwrap! (map-get? carriers visiting-carrier) err-carrier-not-found))
      (total-charge (calculate-total-charge voice-minutes data-mb sms-count))
    )
    (asserts! (is-eq tx-sender visiting-carrier) err-not-authorized)
    
    ;; Record session
    (map-set roaming-sessions new-session-id
      {
        subscriber-id: subscriber-id,
        home-carrier: home-carrier,
        visiting-carrier: visiting-carrier,
        session-start: stacks-block-height,
        session-end: stacks-block-height,
        voice-minutes: voice-minutes,
        data-mb: data-mb,
        sms-count: sms-count,
        total-charge: total-charge,
        settled: false
      }
    )
    
    ;; Update carrier balances
    (map-set carriers home-carrier
      (merge home-data
        {
          total-charges-owed: (+ (get total-charges-owed home-data) total-charge)
        }
      )
    )
    
    (map-set carriers visiting-carrier
      (merge visiting-data
        {
          total-charges-due: (+ (get total-charges-due visiting-data) total-charge)
        }
      )
    )
    
    ;; Update bilateral balance
    (update-bilateral-balance home-carrier visiting-carrier total-charge)
    
    (var-set session-id-nonce new-session-id)
    (var-set total-roaming-charges (+ (var-get total-roaming-charges) total-charge))
    (ok new-session-id)
  )
)

;; Create settlement between carriers
(define-public (create-settlement
    (other-carrier principal)
    (period-start uint)
    (period-end uint)
    (session-count uint)
    (gross-amount uint))
  (let
    (
      (new-settlement-id (+ (var-get settlement-id-nonce) u1))
      (carrier-data (unwrap! (map-get? carriers tx-sender) err-carrier-not-found))
      (other-data (unwrap! (map-get? carriers other-carrier) err-carrier-not-found))
      (net-amount (calculate-net-amount tx-sender other-carrier))
    )
    (map-set settlements new-settlement-id
      {
        from-carrier: tx-sender,
        to-carrier: other-carrier,
        period-start: period-start,
        period-end: period-end,
        total-sessions: session-count,
        gross-amount: gross-amount,
        net-amount: (if (>= net-amount 0) (to-uint net-amount) u0),
        settled-at: stacks-block-height,
        status: "pending"
      }
    )
    
    (var-set settlement-id-nonce new-settlement-id)
    (ok new-settlement-id)
  )
)

;; Confirm settlement
(define-public (confirm-settlement (settlement-id uint))
  (let
    (
      (settlement (unwrap! (map-get? settlements settlement-id) err-carrier-not-found))
    )
    (asserts! (is-eq tx-sender (get to-carrier settlement)) err-not-authorized)
    (asserts! (is-eq (get status settlement) "pending") err-already-settled)
    
    (map-set settlements settlement-id
      (merge settlement { status: "confirmed" })
    )
    (ok true)
  )
)

;; Raise a dispute
(define-public (raise-dispute
    (settlement-id uint)
    (reason (string-ascii 300))
    (disputed-amount uint))
  (let
    (
      (new-dispute-id (+ (var-get dispute-id-nonce) u1))
      (settlement (unwrap! (map-get? settlements settlement-id) err-carrier-not-found))
    )
    (asserts! 
      (or 
        (is-eq tx-sender (get from-carrier settlement))
        (is-eq tx-sender (get to-carrier settlement))
      )
      err-not-authorized
    )
    
    (map-set disputes new-dispute-id
      {
        settlement-id: settlement-id,
        raised-by: tx-sender,
        reason: reason,
        disputed-amount: disputed-amount,
        raised-at: stacks-block-height,
        resolved: false,
        resolution: ""
      }
    )
    
    (var-set dispute-id-nonce new-dispute-id)
    (ok new-dispute-id)
  )
)

;; Resolve a dispute
(define-public (resolve-dispute
    (dispute-id uint)
    (resolution (string-ascii 300)))
  (let
    (
      (dispute (unwrap! (map-get? disputes dispute-id) err-dispute-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-not-authorized)
    
    (map-set disputes dispute-id
      (merge dispute
        {
          resolved: true,
          resolution: resolution
        }
      )
    )
    (ok true)
  )
)

;; Update carrier status
(define-public (update-carrier-status (carrier principal) (active bool))
  (let
    (
      (carrier-data (unwrap! (map-get? carriers carrier) err-carrier-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-not-authorized)
    
    (map-set carriers carrier
      (merge carrier-data { active: active })
    )
    (ok true)
  )
)

;; read only functions

;; Get carrier information
(define-read-only (get-carrier (carrier principal))
  (map-get? carriers carrier)
)

;; Get roaming session details
(define-read-only (get-session (session-id uint))
  (map-get? roaming-sessions session-id)
)

;; Get settlement details
(define-read-only (get-settlement (settlement-id uint))
  (map-get? settlements settlement-id)
)

;; Get dispute details
(define-read-only (get-dispute (dispute-id uint))
  (map-get? disputes dispute-id)
)

;; Get bilateral balance
(define-read-only (get-bilateral-balance (carrier-a principal) (carrier-b principal))
  (default-to 0 (map-get? bilateral-balances { carrier-a: carrier-a, carrier-b: carrier-b }))
)

;; Get platform statistics
(define-read-only (get-platform-stats)
  {
    total-carriers: (var-get carrier-id-nonce),
    total-sessions: (var-get session-id-nonce),
    total-settlements: (var-get settlement-id-nonce),
    total-disputes: (var-get dispute-id-nonce),
    total-charges: (var-get total-roaming-charges)
  }
)

;; Get carrier balance summary
(define-read-only (get-carrier-balance (carrier principal))
  (match (map-get? carriers carrier)
    data
      (ok {
        charges-owed: (get total-charges-owed data),
        charges-due: (get total-charges-due data),
        net-position: (- (get total-charges-due data) (get total-charges-owed data))
      })
    err-carrier-not-found
  )
)

;; private functions

;; Calculate total charge for a session
(define-private (calculate-total-charge (voice-minutes uint) (data-mb uint) (sms-count uint))
  (+
    (* voice-minutes voice-rate-per-minute)
    (+ (* data-mb data-rate-per-mb) (* sms-count sms-rate-per-message))
  )
)

;; Update bilateral balance
(define-private (update-bilateral-balance (carrier-a principal) (carrier-b principal) (amount uint))
  (let
    (
      (current-balance (get-bilateral-balance carrier-a carrier-b))
      (new-balance (+ current-balance (to-int amount)))
    )
    (map-set bilateral-balances
      { carrier-a: carrier-a, carrier-b: carrier-b }
      new-balance
    )
  )
)

;; Calculate net amount between carriers
(define-private (calculate-net-amount (carrier-a principal) (carrier-b principal))
  (get-bilateral-balance carrier-a carrier-b)
)

