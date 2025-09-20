;; title: pool-contributions
;; version: 1.0.0
;; summary: Smart contract to manage pooled insurance funds and member contributions
;; description: Handles member registration, contribution tracking, and fund management for peer-to-peer insurance pool

;; constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u100))
(define-constant ERR_INSUFFICIENT_FUNDS (err u101))
(define-constant ERR_MEMBER_NOT_FOUND (err u102))
(define-constant ERR_MEMBER_ALREADY_EXISTS (err u103))
(define-constant ERR_INVALID_AMOUNT (err u104))
(define-constant ERR_MEMBER_INACTIVE (err u105))
(define-constant ERR_MINIMUM_CONTRIBUTION (err u106))
(define-constant ERR_WITHDRAWAL_LOCKED (err u107))
(define-constant ERR_POOL_DEPLETED (err u108))

;; Minimum contribution amounts
(define-constant MIN_INITIAL_CONTRIBUTION u10000) ;; 10,000 microSTX
(define-constant MIN_REGULAR_CONTRIBUTION u1000)  ;; 1,000 microSTX
(define-constant WITHDRAWAL_PENALTY_RATE u10)     ;; 10% penalty
(define-constant LOCK_PERIOD u144)                ;; ~24 hours in blocks

;; data vars
(define-data-var total-pool-balance uint u0)
(define-data-var total-members uint u0)
(define-data-var next-member-id uint u1)
(define-data-var pool-creation-time uint u0)
(define-data-var emergency-pause bool false)

;; data maps
;; Member information storage
(define-map members
  { member-id: uint }
  {
    address: principal,
    total-contributed: uint,
    join-time: uint,
    last-contribution: uint,
    status: (string-ascii 20),
    withdrawal-locked-until: uint,
    contribution-count: uint
  }
)

;; Address to member ID mapping
(define-map address-to-member-id
  { address: principal }
  { member-id: uint }
)

;; Contribution history tracking
(define-map contribution-history
  { member-id: uint, contribution-id: uint }
  {
    amount: uint,
    timestamp: uint,
    block-height: uint
  }
)

;; Member contribution counts for history indexing
(define-map member-contribution-counts
  { member-id: uint }
  { count: uint }
)

;; Pool statistics tracking
(define-map daily-stats
  { day: uint }
  {
    total-contributions: uint,
    new-members: uint,
    withdrawals: uint
  }
)

;; public functions

;; Initialize pool with creation timestamp
(define-public (initialize-pool)
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (var-set pool-creation-time stacks-block-height)
    (ok true)
  )
)

;; Join the insurance pool with initial contribution
(define-public (join-pool (initial-contribution uint))
  (let (
    (member-exists (map-get? address-to-member-id { address: tx-sender }))
    (current-member-id (var-get next-member-id))
    (current-time stacks-block-height)
  )
    ;; Check if member already exists
    (asserts! (is-none member-exists) ERR_MEMBER_ALREADY_EXISTS)
    
    ;; Validate minimum contribution
    (asserts! (>= initial-contribution MIN_INITIAL_CONTRIBUTION) ERR_MINIMUM_CONTRIBUTION)
    
    ;; Check emergency pause
    (asserts! (not (var-get emergency-pause)) ERR_NOT_AUTHORIZED)
    
    ;; Transfer funds from member to contract
    (try! (stx-transfer? initial-contribution tx-sender (as-contract tx-sender)))
    
    ;; Create member record
    (map-set members
      { member-id: current-member-id }
      {
        address: tx-sender,
        total-contributed: initial-contribution,
        join-time: current-time,
        last-contribution: current-time,
        status: "active",
        withdrawal-locked-until: (+ current-time LOCK_PERIOD),
        contribution-count: u1
      }
    )
    
    ;; Create address to member ID mapping
    (map-set address-to-member-id
      { address: tx-sender }
      { member-id: current-member-id }
    )
    
    ;; Record contribution history
    (map-set contribution-history
      { member-id: current-member-id, contribution-id: u1 }
      {
        amount: initial-contribution,
        timestamp: current-time,
        block-height: current-time
      }
    )
    
    ;; Initialize contribution count
    (map-set member-contribution-counts
      { member-id: current-member-id }
      { count: u1 }
    )
    
    ;; Update pool statistics
    (var-set total-pool-balance (+ (var-get total-pool-balance) initial-contribution))
    (var-set total-members (+ (var-get total-members) u1))
    (var-set next-member-id (+ current-member-id u1))
    
    ;; Update daily stats
    (update-daily-stats initial-contribution u1 u0)
    
    (ok current-member-id)
  )
)

;; Add additional funds to member's contribution
(define-public (contribute-funds (amount uint))
  (let (
    (member-lookup (map-get? address-to-member-id { address: tx-sender }))
  )
    (match member-lookup
      member-info
      (let (
        (member-id (get member-id member-info))
        (member-data (unwrap! (map-get? members { member-id: member-id }) ERR_MEMBER_NOT_FOUND))
        (current-time stacks-block-height)
        (contribution-count (get contribution-count member-data))
        (next-contribution-id (+ contribution-count u1))
      )
        ;; Validate member is active
        (asserts! (is-eq (get status member-data) "active") ERR_MEMBER_INACTIVE)
        
        ;; Validate minimum contribution
        (asserts! (>= amount MIN_REGULAR_CONTRIBUTION) ERR_MINIMUM_CONTRIBUTION)
        
        ;; Check emergency pause
        (asserts! (not (var-get emergency-pause)) ERR_NOT_AUTHORIZED)
        
        ;; Transfer funds
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        ;; Update member record
        (map-set members
          { member-id: member-id }
          (merge member-data {
            total-contributed: (+ (get total-contributed member-data) amount),
            last-contribution: current-time,
            contribution-count: next-contribution-id
          })
        )
        
        ;; Record contribution history
        (map-set contribution-history
          { member-id: member-id, contribution-id: next-contribution-id }
          {
            amount: amount,
            timestamp: current-time,
            block-height: current-time
          }
        )
        
        ;; Update contribution count
        (map-set member-contribution-counts
          { member-id: member-id }
          { count: next-contribution-id }
        )
        
        ;; Update pool balance
        (var-set total-pool-balance (+ (var-get total-pool-balance) amount))
        
        ;; Update daily stats
        (update-daily-stats amount u0 u0)
        
        (ok true)
      )
      ERR_MEMBER_NOT_FOUND
    )
  )
)

;; Withdraw contribution with penalty (emergency only)
(define-public (withdraw-contribution (amount uint))
  (let (
    (member-lookup (map-get? address-to-member-id { address: tx-sender }))
  )
    (match member-lookup
      member-info
      (let (
        (member-id (get member-id member-info))
        (member-data (unwrap! (map-get? members { member-id: member-id }) ERR_MEMBER_NOT_FOUND))
        (current-time stacks-block-height)
        (penalty-amount (/ (* amount WITHDRAWAL_PENALTY_RATE) u100))
        (withdrawal-amount (- amount penalty-amount))
      )
        ;; Check withdrawal lock period
        (asserts! (>= current-time (get withdrawal-locked-until member-data)) ERR_WITHDRAWAL_LOCKED)
        
        ;; Validate member has sufficient contribution
        (asserts! (<= amount (get total-contributed member-data)) ERR_INSUFFICIENT_FUNDS)
        
        ;; Check pool has sufficient balance
        (asserts! (<= withdrawal-amount (var-get total-pool-balance)) ERR_POOL_DEPLETED)
        
        ;; Transfer funds back to member (minus penalty)
        (try! (as-contract (stx-transfer? withdrawal-amount tx-sender (get address member-data))))
        
        ;; Update member record
        (map-set members
          { member-id: member-id }
          (merge member-data {
            total-contributed: (- (get total-contributed member-data) amount),
            withdrawal-locked-until: (+ current-time LOCK_PERIOD)
          })
        )
        
        ;; Update pool balance (penalty remains in pool)
        (var-set total-pool-balance (- (var-get total-pool-balance) withdrawal-amount))
        
        ;; Update daily stats
        (update-daily-stats u0 u0 withdrawal-amount)
        
        (ok withdrawal-amount)
      )
      ERR_MEMBER_NOT_FOUND
    )
  )
)

;; Emergency pause function (owner only)
(define-public (toggle-emergency-pause)
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (var-set emergency-pause (not (var-get emergency-pause)))
    (ok (var-get emergency-pause))
  )
)

;; read only functions

;; Get member information by address
(define-read-only (get-member-info (member-address principal))
  (match (map-get? address-to-member-id { address: member-address })
    member-info
    (map-get? members { member-id: (get member-id member-info) })
    none
  )
)

;; Get member information by ID
(define-read-only (get-member-by-id (member-id uint))
  (map-get? members { member-id: member-id })
)

;; Get total pool balance
(define-read-only (get-pool-balance)
  (var-get total-pool-balance)
)

;; Get total number of members
(define-read-only (get-member-count)
  (var-get total-members)
)

;; Get contribution history for a member
(define-read-only (get-contribution-history (member-address principal) (contribution-id uint))
  (match (map-get? address-to-member-id { address: member-address })
    member-info
    (map-get? contribution-history 
      { member-id: (get member-id member-info), contribution-id: contribution-id })
    none
  )
)

;; Get member's total contribution count
(define-read-only (get-member-contribution-count (member-address principal))
  (match (map-get? address-to-member-id { address: member-address })
    member-info
    (map-get? member-contribution-counts { member-id: (get member-id member-info) })
    none
  )
)

;; Get daily statistics
(define-read-only (get-daily-stats (day uint))
  (map-get? daily-stats { day: day })
)

;; Get pool creation time
(define-read-only (get-pool-creation-time)
  (var-get pool-creation-time)
)

;; Check if emergency pause is active
(define-read-only (is-emergency-paused)
  (var-get emergency-pause)
)

;; Get member ID from address
(define-read-only (get-member-id (member-address principal))
  (map-get? address-to-member-id { address: member-address })
)

;; private functions

;; Update daily statistics
(define-private (update-daily-stats (contribution uint) (new-members uint) (withdrawals uint))
  (let (
    (current-day (/ stacks-block-height u144)) ;; Approximate day based on blocks
    (current-stats (default-to 
      { total-contributions: u0, new-members: u0, withdrawals: u0 }
      (map-get? daily-stats { day: current-day })
    ))
  )
    (map-set daily-stats
      { day: current-day }
      {
        total-contributions: (+ (get total-contributions current-stats) contribution),
        new-members: (+ (get new-members current-stats) new-members),
        withdrawals: (+ (get withdrawals current-stats) withdrawals)
      }
    )
  )
)

