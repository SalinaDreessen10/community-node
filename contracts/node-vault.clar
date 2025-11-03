;; node-vault
;; Secure vault for holding and releasing assets related to node

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-insufficient-balance (err u102))
(define-constant err-invalid-amount (err u103))
(define-constant err-not-found (err u104))
(define-constant err-locked (err u105))
(define-constant err-invalid-oracle (err u106))
(define-constant err-minimum-stake (err u107))
(define-constant err-already-registered (err u108))
(define-constant err-withdrawal-too-soon (err u109))

;; Data Variables
(define-data-var contract-admin principal contract-owner)
(define-data-var minimum-stake uint u1000000) ;; 1 STX in micro-STX
(define-data-var withdrawal-delay uint u1440) ;; ~10 days in blocks
(define-data-var total-staked uint u0)
(define-data-var total-rewards-distributed uint u0)
(define-data-var node-counter uint u0)

;; Data Maps
(define-map authorized-oracles principal bool)

(define-map node-operators
  principal
  {
    staked-amount: uint,
    rewards-earned: uint,
    last-reward-claim: uint,
    registered-at: uint,
    uptime-score: uint,
    total-slashed: uint,
    withdrawal-requested-at: (optional uint),
    withdrawal-amount: (optional uint),
    active: bool
  }
)

(define-map node-performance
  { operator: principal, period: uint }
  {
    uptime-percentage: uint,
    requests-served: uint,
    avg-response-time: uint,
    verified-by: principal,
    verified-at: uint
  }
)

(define-map operator-rewards
  { operator: principal, reward-id: uint }
  {
    amount: uint,
    reason: (string-ascii 50),
    claimed: bool,
    issued-at: uint
  }
)

(define-map operator-reward-count principal uint)

(define-map slashing-events
  { operator: principal, event-id: uint }
  {
    amount: uint,
    reason: (string-ascii 100),
    initiated-by: principal,
    executed-at: uint
  }
)

(define-map operator-slashing-count principal uint)

(define-map vault-balances principal uint)

;; Authorization Functions
(define-private (is-contract-admin (caller principal))
  (is-eq caller (var-get contract-admin))
)

(define-private (is-authorized-oracle (caller principal))
  (default-to false (map-get? authorized-oracles caller))
)

(define-private (is-active-operator (operator principal))
  (match (map-get? node-operators operator)
    op-data (get active op-data)
    false
  )
)

;; Admin Functions
(define-public (set-contract-admin (new-admin principal))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (var-set contract-admin new-admin))
  )
)

(define-public (add-authorized-oracle (oracle principal))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (map-set authorized-oracles oracle true)
    (ok true)
  )
)

(define-public (remove-authorized-oracle (oracle principal))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (map-delete authorized-oracles oracle)
    (ok true)
  )
)

(define-public (set-minimum-stake (amount uint))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (var-set minimum-stake amount))
  )
)

(define-public (set-withdrawal-delay (blocks uint))
  (begin
    (asserts! (is-contract-admin tx-sender) err-owner-only)
    (ok (var-set withdrawal-delay blocks))
  )
)

;; Core Vault Functions
(define-public (deposit-stake (amount uint))
  (let
    (
      (sender tx-sender)
      (current-block stacks-block-height)
      (existing-operator (map-get? node-operators sender))
    )
    (asserts! (>= amount (var-get minimum-stake)) err-minimum-stake)
    
    (match existing-operator
      op-data
        ;; Update existing operator
        (begin
          (try! (stx-transfer? amount sender (as-contract tx-sender)))
          (map-set node-operators sender
            (merge op-data {
              staked-amount: (+ (get staked-amount op-data) amount),
              active: true
            })
          )
          (var-set total-staked (+ (var-get total-staked) amount))
          (ok true)
        )
      ;; New operator registration
      (begin
        (try! (stx-transfer? amount sender (as-contract tx-sender)))
        (map-set node-operators sender {
          staked-amount: amount,
          rewards-earned: u0,
          last-reward-claim: current-block,
          registered-at: current-block,
          uptime-score: u100,
          total-slashed: u0,
          withdrawal-requested-at: none,
          withdrawal-amount: none,
          active: true
        })
        (var-set total-staked (+ (var-get total-staked) amount))
        (var-set node-counter (+ (var-get node-counter) u1))
        (ok true)
      )
    )
  )
)

(define-public (request-withdrawal (amount uint))
  (let
    (
      (sender tx-sender)
      (current-block stacks-block-height)
      (operator (unwrap! (map-get? node-operators sender) err-not-found))
    )
    (asserts! (is-active-operator sender) err-not-authorized)
    (asserts! (<= amount (get staked-amount operator)) err-insufficient-balance)
    
    (map-set node-operators sender
      (merge operator {
        withdrawal-requested-at: (some current-block),
        withdrawal-amount: (some amount)
      })
    )
    (ok true)
  )
)

(define-public (execute-withdrawal)
  (let
    (
      (sender tx-sender)
      (current-block stacks-block-height)
      (operator (unwrap! (map-get? node-operators sender) err-not-found))
      (requested-at (unwrap! (get withdrawal-requested-at operator) err-not-found))
      (amount (unwrap! (get withdrawal-amount operator) err-not-found))
    )
    (asserts! (>= (- current-block requested-at) (var-get withdrawal-delay)) err-withdrawal-too-soon)
    
    (try! (as-contract (stx-transfer? amount tx-sender sender)))
    
    (let
      (
        (new-staked (- (get staked-amount operator) amount))
      )
      (map-set node-operators sender
        (merge operator {
          staked-amount: new-staked,
          withdrawal-requested-at: none,
          withdrawal-amount: none,
          active: (> new-staked u0)
        })
      )
      (var-set total-staked (- (var-get total-staked) amount))
      (ok true)
    )
  )
)

(define-public (issue-reward
  (operator principal)
  (amount uint)
  (reason (string-ascii 50))
)
  (let
    (
      (oracle tx-sender)
      (current-block stacks-block-height)
      (op-data (unwrap! (map-get? node-operators operator) err-not-found))
      (reward-count (default-to u0 (map-get? operator-reward-count operator)))
    )
    (asserts! (is-authorized-oracle oracle) err-not-authorized)
    (asserts! (is-active-operator operator) err-not-authorized)
    
    (map-set operator-rewards
      { operator: operator, reward-id: reward-count }
      {
        amount: amount,
        reason: reason,
        claimed: false,
        issued-at: current-block
      }
    )
    
    (map-set operator-reward-count operator (+ reward-count u1))
    
    (map-set node-operators operator
      (merge op-data {
        rewards-earned: (+ (get rewards-earned op-data) amount)
      })
    )
    
    (ok reward-count)
  )
)

(define-public (claim-reward (reward-id uint))
  (let
    (
      (sender tx-sender)
      (reward (unwrap! (map-get? operator-rewards { operator: sender, reward-id: reward-id }) err-not-found))
    )
    (asserts! (not (get claimed reward)) err-not-authorized)
    
    (try! (as-contract (stx-transfer? (get amount reward) tx-sender sender)))
    
    (map-set operator-rewards
      { operator: sender, reward-id: reward-id }
      (merge reward { claimed: true })
    )
    
    (var-set total-rewards-distributed (+ (var-get total-rewards-distributed) (get amount reward)))
    (ok true)
  )
)

(define-public (process-slashing
  (operator principal)
  (amount uint)
  (reason (string-ascii 100))
)
  (let
    (
      (oracle tx-sender)
      (current-block stacks-block-height)
      (op-data (unwrap! (map-get? node-operators operator) err-not-found))
      (slash-count (default-to u0 (map-get? operator-slashing-count operator)))
    )
    (asserts! (is-authorized-oracle oracle) err-not-authorized)
    (asserts! (<= amount (get staked-amount op-data)) err-insufficient-balance)
    
    (map-set slashing-events
      { operator: operator, event-id: slash-count }
      {
        amount: amount,
        reason: reason,
        initiated-by: oracle,
        executed-at: current-block
      }
    )
    
    (map-set operator-slashing-count operator (+ slash-count u1))
    
    (map-set node-operators operator
      (merge op-data {
        staked-amount: (- (get staked-amount op-data) amount),
        total-slashed: (+ (get total-slashed op-data) amount)
      })
    )
    
    (var-set total-staked (- (var-get total-staked) amount))
    (ok slash-count)
  )
)

(define-public (report-node-performance
  (operator principal)
  (period uint)
  (uptime-percentage uint)
  (requests-served uint)
  (avg-response-time uint)
)
  (let
    (
      (oracle tx-sender)
      (current-block stacks-block-height)
    )
    (asserts! (is-authorized-oracle oracle) err-not-authorized)
    (asserts! (is-active-operator operator) err-not-authorized)
    
    (map-set node-performance
      { operator: operator, period: period }
      {
        uptime-percentage: uptime-percentage,
        requests-served: requests-served,
        avg-response-time: avg-response-time,
        verified-by: oracle,
        verified-at: current-block
      }
    )
    
    (ok true)
  )
)

;; Read-only Functions
(define-read-only (get-operator-info (operator principal))
  (ok (map-get? node-operators operator))
)

(define-read-only (get-performance-data (operator principal) (period uint))
  (ok (map-get? node-performance { operator: operator, period: period }))
)

(define-read-only (get-reward-info (operator principal) (reward-id uint))
  (ok (map-get? operator-rewards { operator: operator, reward-id: reward-id }))
)

(define-read-only (get-slashing-event (operator principal) (event-id uint))
  (ok (map-get? slashing-events { operator: operator, event-id: event-id }))
)

(define-read-only (get-operator-reward-count (operator principal))
  (ok (default-to u0 (map-get? operator-reward-count operator)))
)

(define-read-only (get-operator-slashing-count (operator principal))
  (ok (default-to u0 (map-get? operator-slashing-count operator)))
)

(define-read-only (get-total-staked)
  (ok (var-get total-staked))
)

(define-read-only (get-total-rewards-distributed)
  (ok (var-get total-rewards-distributed))
)

(define-read-only (get-node-counter)
  (ok (var-get node-counter))
)

(define-read-only (get-minimum-stake)
  (ok (var-get minimum-stake))
)

(define-read-only (get-withdrawal-delay)
  (ok (var-get withdrawal-delay))
)

(define-read-only (is-oracle-authorized (oracle principal))
  (ok (is-authorized-oracle oracle))
)

(define-read-only (get-contract-admin)
  (ok (var-get contract-admin))
)

;; Initialize contract owner as authorized oracle
(map-set authorized-oracles contract-owner true)

;; title: node-vault
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

