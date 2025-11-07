;; title: merchandise-presale-coordinator
;; version: 1.0.0
;; summary: Concert merchandise presale platform for fan-funded production
;; description: Collects pre-orders with escrow payments, triggers production when threshold met,
;;              manages size exchanges and delivery logistics, and refunds if production cancelled

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-insufficient-payment (err u104))
(define-constant err-campaign-inactive (err u105))
(define-constant err-campaign-ended (err u106))
(define-constant err-already-ordered (err u107))
(define-constant err-invalid-size (err u108))
(define-constant err-threshold-not-met (err u109))
(define-constant err-production-triggered (err u110))
(define-constant err-refund-unavailable (err u111))
(define-constant err-invalid-campaign (err u112))

;; Data Variables
(define-data-var campaign-nonce uint u0)
(define-data-var order-nonce uint u0)
(define-data-var platform-fee-percentage uint u2) ;; 2% platform fee

;; Data Maps

;; Store presale campaigns
(define-map campaigns
  { campaign-id: uint }
  {
    artist: principal,
    item-name: (string-ascii 100),
    description: (string-ascii 300),
    regular-price: uint,
    presale-price: uint,
    min-orders: uint,
    deadline: uint,
    production-triggered: bool,
    cancelled: bool,
    total-orders: uint,
    total-funds: uint,
    created-at: uint
  }
)

;; Store individual pre-orders
(define-map orders
  { order-id: uint }
  {
    campaign-id: uint,
    buyer: principal,
    size: (string-ascii 10),
    quantity: uint,
    amount-paid: uint,
    refunded: bool,
    delivered: bool,
    exchange-requested: bool,
    ordered-at: uint
  }
)

;; Track buyer orders per campaign (prevent duplicate orders)
(define-map buyer-campaign-orders
  { buyer: principal, campaign-id: uint }
  { order-id: uint, has-order: bool }
)

;; Track campaign orders for iteration
(define-map campaign-order-list
  { campaign-id: uint, order-index: uint }
  { order-id: uint }
)

;; Track artist statistics
(define-map artist-stats
  { artist: principal }
  {
    total-campaigns: uint,
    successful-campaigns: uint,
    total-revenue: uint,
    total-orders-fulfilled: uint
  }
)

;; Track buyer statistics
(define-map buyer-stats
  { buyer: principal }
  {
    total-orders: uint,
    total-spent: uint,
    campaigns-supported: uint
  }
)

;; Public Functions

;; Create a presale campaign
(define-public (create-campaign
    (item-name (string-ascii 100))
    (description (string-ascii 300))
    (regular-price uint)
    (presale-price uint)
    (min-orders uint)
    (deadline uint)
  )
  (let
    (
      (campaign-id (+ (var-get campaign-nonce) u1))
      (artist tx-sender)
    )
    ;; Validate inputs
    (asserts! (> regular-price presale-price) err-invalid-campaign)
    (asserts! (> presale-price u0) err-invalid-campaign)
    (asserts! (> min-orders u0) err-invalid-campaign)
    (asserts! (> deadline stacks-block-height) err-invalid-campaign)
    
    ;; Create campaign
    (map-set campaigns
      { campaign-id: campaign-id }
      {
        artist: artist,
        item-name: item-name,
        description: description,
        regular-price: regular-price,
        presale-price: presale-price,
        min-orders: min-orders,
        deadline: deadline,
        production-triggered: false,
        cancelled: false,
        total-orders: u0,
        total-funds: u0,
        created-at: stacks-block-height
      }
    )
    
    ;; Update artist stats
    (update-artist-campaign-stats artist)
    
    ;; Increment nonce
    (var-set campaign-nonce campaign-id)
    
    (ok campaign-id)
  )
)

;; Place a pre-order
(define-public (place-order
    (campaign-id uint)
    (size (string-ascii 10))
    (quantity uint)
  )
  (let
    (
      (campaign (unwrap! (map-get? campaigns { campaign-id: campaign-id }) err-not-found))
      (buyer tx-sender)
      (price-per-item (get presale-price campaign))
      (total-amount (* price-per-item quantity))
      (artist (get artist campaign))
      (platform-fee (/ (* total-amount (var-get platform-fee-percentage)) u100))
      (artist-amount (- total-amount platform-fee))
      (order-id (+ (var-get order-nonce) u1))
      (current-orders (get total-orders campaign))
    )
    ;; Validate campaign is active
    (asserts! (not (get cancelled campaign)) err-campaign-inactive)
    (asserts! (<= stacks-block-height (get deadline campaign)) err-campaign-ended)
    (asserts! (not (get production-triggered campaign)) err-production-triggered)
    
    ;; Check if buyer already has an order for this campaign
    (asserts! (is-none (map-get? buyer-campaign-orders { buyer: buyer, campaign-id: campaign-id })) err-already-ordered)
    
    ;; Validate quantity
    (asserts! (> quantity u0) err-invalid-campaign)
    
    ;; Transfer payment (held in escrow by contract)
    (try! (stx-transfer? total-amount buyer (as-contract tx-sender)))
    
    ;; Create order
    (map-set orders
      { order-id: order-id }
      {
        campaign-id: campaign-id,
        buyer: buyer,
        size: size,
        quantity: quantity,
        amount-paid: total-amount,
        refunded: false,
        delivered: false,
        exchange-requested: false,
        ordered-at: stacks-block-height
      }
    )
    
    ;; Track buyer's order for this campaign
    (map-set buyer-campaign-orders
      { buyer: buyer, campaign-id: campaign-id }
      { order-id: order-id, has-order: true }
    )
    
    ;; Add order to campaign order list
    (map-set campaign-order-list
      { campaign-id: campaign-id, order-index: current-orders }
      { order-id: order-id }
    )
    
    ;; Update campaign totals
    (map-set campaigns
      { campaign-id: campaign-id }
      (merge campaign {
        total-orders: (+ current-orders u1),
        total-funds: (+ (get total-funds campaign) total-amount)
      })
    )
    
    ;; Update buyer stats
    (update-buyer-order-stats buyer total-amount campaign-id)
    
    ;; Increment order nonce
    (var-set order-nonce order-id)
    
    (ok order-id)
  )
)

;; Trigger production (artist or auto when threshold met)
(define-public (trigger-production (campaign-id uint))
  (let
    (
      (campaign (unwrap! (map-get? campaigns { campaign-id: campaign-id }) err-not-found))
      (artist (get artist campaign))
    )
    ;; Only artist can trigger
    (asserts! (is-eq tx-sender artist) err-unauthorized)
    
    ;; Validate campaign state
    (asserts! (not (get cancelled campaign)) err-campaign-inactive)
    (asserts! (not (get production-triggered campaign)) err-production-triggered)
    (asserts! (>= (get total-orders campaign) (get min-orders campaign)) err-threshold-not-met)
    
    ;; Mark production as triggered
    (map-set campaigns
      { campaign-id: campaign-id }
      (merge campaign { production-triggered: true })
    )
    
    ;; Release funds to artist (minus platform fee)
    (let
      (
        (total-funds (get total-funds campaign))
        (platform-fee (/ (* total-funds (var-get platform-fee-percentage)) u100))
        (artist-payment (- total-funds platform-fee))
      )
      ;; Transfer to artist
      (try! (as-contract (stx-transfer? artist-payment tx-sender artist)))
      
      ;; Transfer platform fee to owner
      (try! (as-contract (stx-transfer? platform-fee tx-sender contract-owner)))
    )
    
    ;; Update artist stats
    (update-artist-success-stats artist (get total-funds campaign) (get total-orders campaign))
    
    (ok true)
  )
)

;; Cancel campaign (artist only, before production triggered)
(define-public (cancel-campaign (campaign-id uint))
  (let
    (
      (campaign (unwrap! (map-get? campaigns { campaign-id: campaign-id }) err-not-found))
    )
    ;; Only artist can cancel
    (asserts! (is-eq tx-sender (get artist campaign)) err-unauthorized)
    
    ;; Cannot cancel after production triggered
    (asserts! (not (get production-triggered campaign)) err-production-triggered)
    (asserts! (not (get cancelled campaign)) err-campaign-inactive)
    
    ;; Mark as cancelled
    (map-set campaigns
      { campaign-id: campaign-id }
      (merge campaign { cancelled: true })
    )
    
    (ok true)
  )
)

;; Request refund (buyer, if campaign cancelled or deadline passed without threshold)
(define-public (request-refund (campaign-id uint))
  (let
    (
      (campaign (unwrap! (map-get? campaigns { campaign-id: campaign-id }) err-not-found))
      (buyer tx-sender)
      (buyer-order-info (unwrap! (map-get? buyer-campaign-orders { buyer: buyer, campaign-id: campaign-id }) err-not-found))
      (order-id (get order-id buyer-order-info))
      (order (unwrap! (map-get? orders { order-id: order-id }) err-not-found))
    )
    ;; Validate refund eligibility
    (asserts! (or
      (get cancelled campaign)
      (and
        (> stacks-block-height (get deadline campaign))
        (< (get total-orders campaign) (get min-orders campaign))
      )
    ) err-refund-unavailable)
    
    ;; Check not already refunded
    (asserts! (not (get refunded order)) err-refund-unavailable)
    (asserts! (not (get production-triggered campaign)) err-production-triggered)
    
    ;; Process refund
    (let
      (
        (refund-amount (get amount-paid order))
      )
      ;; Transfer refund
      (try! (as-contract (stx-transfer? refund-amount tx-sender buyer)))
      
      ;; Mark order as refunded
      (map-set orders
        { order-id: order-id }
        (merge order { refunded: true })
      )
    )
    
    (ok true)
  )
)

;; Mark order as delivered (artist only)
(define-public (mark-delivered (order-id uint))
  (let
    (
      (order (unwrap! (map-get? orders { order-id: order-id }) err-not-found))
      (campaign-id (get campaign-id order))
      (campaign (unwrap! (map-get? campaigns { campaign-id: campaign-id }) err-not-found))
    )
    ;; Only artist can mark delivered
    (asserts! (is-eq tx-sender (get artist campaign)) err-unauthorized)
    
    ;; Mark as delivered
    (map-set orders
      { order-id: order-id }
      (merge order { delivered: true })
    )
    
    (ok true)
  )
)

;; Read-only Functions

;; Get campaign details
(define-read-only (get-campaign (campaign-id uint))
  (map-get? campaigns { campaign-id: campaign-id })
)

;; Get order details
(define-read-only (get-order (order-id uint))
  (map-get? orders { order-id: order-id })
)

;; Check if buyer has order for campaign
(define-read-only (has-order (buyer principal) (campaign-id uint))
  (match (map-get? buyer-campaign-orders { buyer: buyer, campaign-id: campaign-id })
    order-info (ok (get has-order order-info))
    (ok false)
  )
)

;; Get artist statistics
(define-read-only (get-artist-stats (artist principal))
  (default-to
    { total-campaigns: u0, successful-campaigns: u0, total-revenue: u0, total-orders-fulfilled: u0 }
    (map-get? artist-stats { artist: artist })
  )
)

;; Get buyer statistics
(define-read-only (get-buyer-stats (buyer principal))
  (default-to
    { total-orders: u0, total-spent: u0, campaigns-supported: u0 }
    (map-get? buyer-stats { buyer: buyer })
  )
)

;; Get platform fee
(define-read-only (get-platform-fee)
  (ok (var-get platform-fee-percentage))
)

;; Get total campaigns
(define-read-only (get-campaign-count)
  (ok (var-get campaign-nonce))
)

;; Get total orders
(define-read-only (get-order-count)
  (ok (var-get order-nonce))
)

;; Check if campaign reached threshold
(define-read-only (is-threshold-met (campaign-id uint))
  (match (map-get? campaigns { campaign-id: campaign-id })
    campaign (ok (>= (get total-orders campaign) (get min-orders campaign)))
    err-not-found
  )
)

;; Private Functions

;; Update artist campaign creation stats
(define-private (update-artist-campaign-stats (artist principal))
  (let
    (
      (current-stats (get-artist-stats artist))
    )
    (map-set artist-stats
      { artist: artist }
      (merge current-stats {
        total-campaigns: (+ (get total-campaigns current-stats) u1)
      })
    )
  )
)

;; Update artist success stats
(define-private (update-artist-success-stats (artist principal) (revenue uint) (order-count uint))
  (let
    (
      (current-stats (get-artist-stats artist))
    )
    (map-set artist-stats
      { artist: artist }
      (merge current-stats {
        successful-campaigns: (+ (get successful-campaigns current-stats) u1),
        total-revenue: (+ (get total-revenue current-stats) revenue),
        total-orders-fulfilled: (+ (get total-orders-fulfilled current-stats) order-count)
      })
    )
  )
)

;; Update buyer order stats
(define-private (update-buyer-order-stats (buyer principal) (amount uint) (campaign-id uint))
  (let
    (
      (current-stats (get-buyer-stats buyer))
    )
    (map-set buyer-stats
      { buyer: buyer }
      (merge current-stats {
        total-orders: (+ (get total-orders current-stats) u1),
        total-spent: (+ (get total-spent current-stats) amount),
        campaigns-supported: (+ (get campaigns-supported current-stats) u1)
      })
    )
  )
)

