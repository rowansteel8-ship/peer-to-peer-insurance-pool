;; title: claim-processing
;; version: 1.0.0
;; summary: Smart contract to evaluate and settle insurance claims
;; description: Manages claim submissions, community evaluation, approval processes, and fund disbursement for peer-to-peer insurance

;; constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u200))
(define-constant ERR_CLAIM_NOT_FOUND (err u201))
(define-constant ERR_CLAIM_ALREADY_EXISTS (err u202))
(define-constant ERR_INVALID_AMOUNT (err u203))
(define-constant ERR_CLAIM_EXPIRED (err u204))
(define-constant ERR_CLAIM_ALREADY_PROCESSED (err u205))
(define-constant ERR_INSUFFICIENT_VOTES (err u206))
(define-constant ERR_ALREADY_VOTED (err u207))
(define-constant ERR_VOTING_CLOSED (err u208))
(define-constant ERR_MEMBER_NOT_ELIGIBLE (err u209))
(define-constant ERR_CLAIM_REJECTED (err u210))
(define-constant ERR_INSUFFICIENT_POOL_FUNDS (err u211))
(define-constant ERR_INVALID_CLAIM_STATUS (err u212))

;; Claim processing parameters
(define-constant MIN_CLAIM_AMOUNT u1000)      ;; 1,000 microSTX minimum
(define-constant MAX_CLAIM_AMOUNT u1000000)   ;; 1,000,000 microSTX maximum
(define-constant EVALUATION_PERIOD u288)      ;; ~48 hours in blocks
(define-constant MIN_VOTES_REQUIRED u3)       ;; Minimum votes for decision
(define-constant APPROVAL_THRESHOLD u66)      ;; 66% approval required
(define-constant CLAIM_VALIDITY_PERIOD u2160) ;; ~15 days validity

;; Claim statuses
(define-constant STATUS_SUBMITTED "submitted")
(define-constant STATUS_UNDER_REVIEW "under-review")
(define-constant STATUS_APPROVED "approved")
(define-constant STATUS_REJECTED "rejected")
(define-constant STATUS_SETTLED "settled")
(define-constant STATUS_EXPIRED "expired")

;; data vars
(define-data-var next-claim-id uint u1)
(define-data-var total-claims-processed uint u0)
(define-data-var total-amount-settled uint u0)
(define-data-var contract-pause bool false)
(define-data-var evaluation-period-length uint EVALUATION_PERIOD)
(define-data-var minimum-votes uint MIN_VOTES_REQUIRED)

;; data maps
;; Main claims registry
(define-map claims
  { claim-id: uint }
  {
    claimant: principal,
    amount: uint,
    description: (string-ascii 200),
    evidence-hash: (string-ascii 64),
    submission-time: uint,
    evaluation-deadline: uint,
    status: (string-ascii 20),
    votes-for: uint,
    votes-against: uint,
    total-voters: uint,
    settlement-time: (optional uint),
    settlement-amount: (optional uint)
  }
)

;; Voting records for claims
(define-map claim-votes
  { claim-id: uint, voter: principal }
  {
    vote: bool, ;; true = approve, false = reject
    vote-time: uint,
    vote-weight: uint
  }
)

;; Member voting history
(define-map member-voting-history
  { member: principal }
  {
    total-votes: uint,
    votes-for: uint,
    votes-against: uint,
    last-vote-time: uint,
    reputation-score: uint
  }
)

;; Claim evaluation committees (rotating evaluators)
(define-map claim-evaluators
  { claim-id: uint }
  {
    evaluator-1: (optional principal),
    evaluator-2: (optional principal),
    evaluator-3: (optional principal),
    selection-time: uint
  }
)

;; Settlement tracking
(define-map settlements
  { settlement-id: uint }
  {
    claim-id: uint,
    recipient: principal,
    amount: uint,
    settlement-time: uint,
    transaction-hash: (optional (buff 32))
  }
)

;; Member claim history
(define-map member-claim-history
  { member: principal }
  {
    total-claims: uint,
    approved-claims: uint,
    total-claimed-amount: uint,
    total-received-amount: uint,
    last-claim-time: uint
  }
)

;; Claim categories for statistical tracking
(define-map claim-categories
  { category: (string-ascii 50) }
  {
    total-claims: uint,
    approved-claims: uint,
    total-amount: uint,
    avg-processing-time: uint
  }
)

;; public functions

;; Initialize the claim processing system
(define-public (initialize-system)
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (ok true)
  )
)

;; Submit a new insurance claim
(define-public (submit-claim (amount uint) (description (string-ascii 200)) (evidence-hash (string-ascii 64)) (category (string-ascii 50)))
  (let (
    (claim-id (var-get next-claim-id))
    (current-time stacks-block-height)
    (deadline (+ current-time (var-get evaluation-period-length)))
    (member-history (default-to 
      { total-claims: u0, approved-claims: u0, total-claimed-amount: u0, total-received-amount: u0, last-claim-time: u0 }
      (map-get? member-claim-history { member: tx-sender })
    ))
  )
    ;; Validate claim amount
    (asserts! (and (>= amount MIN_CLAIM_AMOUNT) (<= amount MAX_CLAIM_AMOUNT)) ERR_INVALID_AMOUNT)
    
    ;; Check contract not paused
    (asserts! (not (var-get contract-pause)) ERR_NOT_AUTHORIZED)
    
    ;; Create claim record
    (map-set claims
      { claim-id: claim-id }
      {
        claimant: tx-sender,
        amount: amount,
        description: description,
        evidence-hash: evidence-hash,
        submission-time: current-time,
        evaluation-deadline: deadline,
        status: STATUS_SUBMITTED,
        votes-for: u0,
        votes-against: u0,
        total-voters: u0,
        settlement-time: none,
        settlement-amount: none
      }
    )
    
    ;; Update member claim history
    (map-set member-claim-history
      { member: tx-sender }
      (merge member-history {
        total-claims: (+ (get total-claims member-history) u1),
        total-claimed-amount: (+ (get total-claimed-amount member-history) amount),
        last-claim-time: current-time
      })
    )
    
    ;; Update category statistics
    (update-category-stats category amount u0 u0)
    
    ;; Increment claim counter
    (var-set next-claim-id (+ claim-id u1))
    
    (ok claim-id)
  )
)

;; Vote on a claim (approve/reject)
(define-public (vote-on-claim (claim-id uint) (approve bool) (vote-weight uint))
  (let (
    (claim-data (unwrap! (map-get? claims { claim-id: claim-id }) ERR_CLAIM_NOT_FOUND))
    (current-time stacks-block-height)
    (existing-vote (map-get? claim-votes { claim-id: claim-id, voter: tx-sender }))
    (voter-history (default-to
      { total-votes: u0, votes-for: u0, votes-against: u0, last-vote-time: u0, reputation-score: u100 }
      (map-get? member-voting-history { member: tx-sender })
    ))
  )
    ;; Check claim is in correct status
    (asserts! (is-eq (get status claim-data) STATUS_SUBMITTED) ERR_INVALID_CLAIM_STATUS)
    
    ;; Check voting period not expired
    (asserts! (< current-time (get evaluation-deadline claim-data)) ERR_VOTING_CLOSED)
    
    ;; Check voter hasn't already voted
    (asserts! (is-none existing-vote) ERR_ALREADY_VOTED)
    
    ;; Validate vote weight (basic validation - could be enhanced with member contributions)
    (asserts! (and (> vote-weight u0) (<= vote-weight u10)) ERR_INVALID_AMOUNT)
    
    ;; Record the vote
    (map-set claim-votes
      { claim-id: claim-id, voter: tx-sender }
      {
        vote: approve,
        vote-time: current-time,
        vote-weight: vote-weight
      }
    )
    
    ;; Update claim vote counts
    (map-set claims
      { claim-id: claim-id }
      (merge claim-data {
        votes-for: (if approve 
          (+ (get votes-for claim-data) vote-weight) 
          (get votes-for claim-data)),
        votes-against: (if approve 
          (get votes-against claim-data) 
          (+ (get votes-against claim-data) vote-weight)),
        total-voters: (+ (get total-voters claim-data) u1)
      })
    )
    
    ;; Update voter history
    (map-set member-voting-history
      { member: tx-sender }
      (merge voter-history {
        total-votes: (+ (get total-votes voter-history) u1),
        votes-for: (if approve 
          (+ (get votes-for voter-history) u1) 
          (get votes-for voter-history)),
        votes-against: (if approve 
          (get votes-against voter-history) 
          (+ (get votes-against voter-history) u1)),
        last-vote-time: current-time
      })
    )
    
    (ok true)
  )
)

;; Finalize claim evaluation (can be called by anyone after voting period)
(define-public (finalize-claim-evaluation (claim-id uint))
  (let (
    (claim-data (unwrap! (map-get? claims { claim-id: claim-id }) ERR_CLAIM_NOT_FOUND))
    (current-time stacks-block-height)
    (total-votes (+ (get votes-for claim-data) (get votes-against claim-data)))
    (approval-percentage (if (> total-votes u0) 
      (/ (* (get votes-for claim-data) u100) total-votes) 
      u0))
  )
    ;; Check evaluation period has ended
    (asserts! (>= current-time (get evaluation-deadline claim-data)) ERR_VOTING_CLOSED)
    
    ;; Check claim is in submitted status
    (asserts! (is-eq (get status claim-data) STATUS_SUBMITTED) ERR_CLAIM_ALREADY_PROCESSED)
    
    ;; Check minimum votes requirement
    (asserts! (>= (get total-voters claim-data) (var-get minimum-votes)) ERR_INSUFFICIENT_VOTES)
    
    ;; Determine approval based on threshold
    (let (
      (new-status (if (>= approval-percentage APPROVAL_THRESHOLD) STATUS_APPROVED STATUS_REJECTED))
    )
      ;; Update claim status
      (map-set claims
        { claim-id: claim-id }
        (merge claim-data { status: new-status })
      )
      
      ;; If approved, prepare for settlement
      (if (is-eq new-status STATUS_APPROVED)
        (ok { approved: true, claim-id: claim-id })
        (ok { approved: false, claim-id: claim-id })
      )
    )
  )
)

;; Settle approved claim (transfer funds to claimant)
(define-public (settle-claim (claim-id uint))
  (let (
    (claim-data (unwrap! (map-get? claims { claim-id: claim-id }) ERR_CLAIM_NOT_FOUND))
    (current-time stacks-block-height)
    (settlement-amount (get amount claim-data))
  )
    ;; Check claim is approved
    (asserts! (is-eq (get status claim-data) STATUS_APPROVED) ERR_CLAIM_REJECTED)
    
    ;; Check contract not paused
    (asserts! (not (var-get contract-pause)) ERR_NOT_AUTHORIZED)
    
    ;; Note: In a real implementation, this would check pool balance from pool-contributions contract
    ;; For this standalone version, we'll assume funds are available
    
    ;; Update claim as settled
    (map-set claims
      { claim-id: claim-id }
      (merge claim-data {
        status: STATUS_SETTLED,
        settlement-time: (some current-time),
        settlement-amount: (some settlement-amount)
      })
    )
    
    ;; Update member claim history
    (let (
      (member-history (default-to 
        { total-claims: u0, approved-claims: u0, total-claimed-amount: u0, total-received-amount: u0, last-claim-time: u0 }
        (map-get? member-claim-history { member: (get claimant claim-data) })
      ))
    )
      (map-set member-claim-history
        { member: (get claimant claim-data) }
        (merge member-history {
          approved-claims: (+ (get approved-claims member-history) u1),
          total-received-amount: (+ (get total-received-amount member-history) settlement-amount)
        })
      )
    )
    
    ;; Update global statistics
    (var-set total-claims-processed (+ (var-get total-claims-processed) u1))
    (var-set total-amount-settled (+ (var-get total-amount-settled) settlement-amount))
    
    ;; Create settlement record
    (map-set settlements
      { settlement-id: claim-id } ;; Using claim-id as settlement-id for simplicity
      {
        claim-id: claim-id,
        recipient: (get claimant claim-data),
        amount: settlement-amount,
        settlement-time: current-time,
        transaction-hash: none
      }
    )
    
    (ok settlement-amount)
  )
)

;; Emergency pause/unpause (owner only)
(define-public (toggle-contract-pause)
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (var-set contract-pause (not (var-get contract-pause)))
    (ok (var-get contract-pause))
  )
)

;; Update evaluation period (owner only)
(define-public (update-evaluation-period (new-period uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (asserts! (and (>= new-period u144) (<= new-period u1440)) ERR_INVALID_AMOUNT) ;; 1-10 days
    (var-set evaluation-period-length new-period)
    (ok new-period)
  )
)

;; read only functions

;; Get claim details
(define-read-only (get-claim-details (claim-id uint))
  (map-get? claims { claim-id: claim-id })
)

;; Get claim vote by voter
(define-read-only (get-claim-vote (claim-id uint) (voter principal))
  (map-get? claim-votes { claim-id: claim-id, voter: voter })
)

;; Get member voting history
(define-read-only (get-member-voting-history (member principal))
  (map-get? member-voting-history { member: member })
)

;; Get member claim history
(define-read-only (get-member-claim-history (member principal))
  (map-get? member-claim-history { member: member })
)

;; Get settlement details
(define-read-only (get-settlement-details (settlement-id uint))
  (map-get? settlements { settlement-id: settlement-id })
)

;; Get contract statistics
(define-read-only (get-contract-stats)
  {
    total-claims-processed: (var-get total-claims-processed),
    total-amount-settled: (var-get total-amount-settled),
    next-claim-id: (var-get next-claim-id),
    contract-paused: (var-get contract-pause),
    evaluation-period: (var-get evaluation-period-length),
    minimum-votes: (var-get minimum-votes)
  }
)

;; Get category statistics
(define-read-only (get-category-stats (category (string-ascii 50)))
  (map-get? claim-categories { category: category })
)

;; Check if claim can be voted on
(define-read-only (can-vote-on-claim (claim-id uint))
  (match (map-get? claims { claim-id: claim-id })
    claim-data
    (and 
      (is-eq (get status claim-data) STATUS_SUBMITTED)
      (< stacks-block-height (get evaluation-deadline claim-data))
    )
    false
  )
)

;; Get active claims (submitted and under review)
(define-read-only (get-claim-status (claim-id uint))
  (match (map-get? claims { claim-id: claim-id })
    claim-data (some (get status claim-data))
    none
  )
)

;; private functions

;; Update category statistics
(define-private (update-category-stats (category (string-ascii 50)) (amount uint) (approved uint) (processing-time uint))
  (let (
    (current-stats (default-to
      { total-claims: u0, approved-claims: u0, total-amount: u0, avg-processing-time: u0 }
      (map-get? claim-categories { category: category })
    ))
  )
    (map-set claim-categories
      { category: category }
      {
        total-claims: (+ (get total-claims current-stats) u1),
        approved-claims: (+ (get approved-claims current-stats) approved),
        total-amount: (+ (get total-amount current-stats) amount),
        avg-processing-time: (if (> processing-time u0)
          (/ (+ (* (get avg-processing-time current-stats) (get total-claims current-stats)) processing-time)
             (+ (get total-claims current-stats) u1))
          (get avg-processing-time current-stats)
        )
      }
    )
  )
)

