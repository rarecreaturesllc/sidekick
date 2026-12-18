; Native action chains in LiveDrive.drive, at action boundaries only.
; Assume a single active invocation, serialized receipts and faithful risk
; descriptors. Receipt 0 is verified, 1 dispatched, 2 through 4 are terminal
; unsupported, uncertain and denied. This is an abstract model, not a Swift
; translation. Navigation can itself change what is visible on screen.
(set-logic QF_LIA)
(define-fun permits ((proof Bool) (nav Bool)) Bool (or proof nav))
(define-fun continues ((receipt Int)) Bool (or (= receipt 0) (= receipt 1)))
(define-fun advance ((proof Bool) (receipt Int)) Bool (and proof (= receipt 0)))
(declare-const proof Bool)
(declare-const pending Int)
(declare-const receipt Int)
(declare-const nav Bool)
(assert (and (<= 0 pending) (<= 0 receipt) (< receipt 5)))

; Induction base. No unverified dispatches before the first operation.
(push)
(assert (and proof (= pending 0) (not (permits proof false))))
(check-sat)
(pop)
; Step. The remaining permission for an edit equals the predicate that no
; admitted, returning action so far was merely dispatched. The ghost counter
; is independent of the one-bit implementation.
(push)
(assert (= proof (= pending 0)))
(assert (and (permits proof nav) (continues receipt)))
(assert (distinct (advance proof receipt)
        (= (+ pending (ite (= receipt 1) 1 0)) 0)))
(check-sat)
(pop)
; An arbitrary number of successful navigations cannot repair an earlier gap.
(push)
(assert (and (not proof) (permits proof true) (continues receipt)
             (permits (advance proof receipt) false)))
(check-sat)
(pop)
; Even a successful prefix cannot continue through any terminal receipt.
(push)
(assert (and (>= receipt 2) (continues receipt)))
(check-sat)
(pop)
; Concrete pre-fix counterexample. Dispatch, verify a different navigation,
; then consider editing. A last-result-only check permits the edit.
(push)
(assert (= receipt 1))
(assert (and (continues receipt) (permits (advance true receipt) true)
             (permits (advance true 0) false)
             (not (permits (advance (advance true receipt) 0) false))))
(check-sat)
(get-value (receipt))
(pop)

; Exact application ownership must still hold at the permission callback.
; An application instance is distinct from its bundle identifier.
(declare-const original Int)
(declare-const foreground Int)
(declare-const later Int)
(declare-const requested Int)
(declare-const pinned Int)
(declare-const alive Bool)
(declare-const active Bool)
(declare-const authorized Bool)
(define-fun accepted () Bool (and authorized alive active (= original foreground) (= requested pinned)))
(push)
(assert (and accepted (or (distinct foreground original) (distinct requested pinned)
             (not alive) (not active) (not authorized))))
(check-sat)
(pop)
; Counterexample to an unconditional guarantee about future focus. Other
; processes can still change it after the sample and before OS delivery.
(push)
(assert (and accepted (distinct original later)))
(check-sat)
(get-value (original foreground later))
(pop)
