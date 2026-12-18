; Exact integer model of the timer transition at one main-actor wake.
; One acknowledged window = 20ms = 320 samples at 16kHz. The pending suffix
; includes all converted but unacknowledged windows plus a partial window.
(set-logic QF_LIA)
(declare-const h Int)
(declare-const q Int)
(declare-const p Int)
(declare-const total Int)
(declare-const stale Int)
(declare-const base Int)
(assert (and (<= 0 h) (<= 0 q) (<= 0 p) (< p 320) (<= 0 base) (<= 0 stale)))
(assert (<= (+ (* 320 q) p) 4800000))
(assert (= total (+ (* 320 h) (* 320 q) p)))
(declare-const generationOK Bool)
(declare-const phaseOK Bool)
(declare-const captureOK Bool)
(declare-const cancelled Bool)
(declare-const edit Bool)
(declare-const voice Bool)
(declare-const recent Bool)
(declare-const probe Bool)
(declare-const decision Bool)
(define-fun protected () Bool (or voice recent probe decision))
(define-fun left () Int (ite (>= h 15000) 0 (- 15000 h)))
(define-fun valid () Bool (and generationOK phaseOK captureOK (not cancelled)))
; 0 no-op, 1 edited commit, 2 re-arm, 3 pause, 4 meter cut, 5 failed oversize cut.
(define-fun step () Int (ite (not valid) 0
  (ite edit 1 (ite (or (= left 15000) protected) (ite (> left 0) 2 3)
    (ite (> h 15000) 5 4)))))
(define-fun oldCut () Bool (and generationOK phaseOK (not edit)))
(define-fun oldStale () Int (+ stale (div (- total (* 320 h)) 320)))
; 299 seconds of silence then 1s stop. 50-window voice, retained 58-window pre-roll.
; A queued window and partial sample are also present at the rollover.
(push)
(assert (and valid (not edit) (= h (+ 50 50 (mod (- 14950 50) 51))) (= base (* 14892 320)) voice (= q 1) (= p 1) (= stale 0)))
(assert (and oldCut (= oldStale 1) (= step 2) (= left 14892)))
(check-sat)
(pop)
; A disarmed task can no longer commit, cut, pause or reschedule.
(push)
(assert (and (or (not generationOK) (not phaseOK) (not captureOK) cancelled) (distinct step 0)))
(check-sat)
(pop)
; Edited requests preserve the explicit review path even at full capacity.
(push)
(assert (and valid edit (distinct step 1)))
(check-sat)
(pop)
; Every active, incomplete or pending-only turn below capacity is protected.
(push)
(assert (and valid (not edit) (< h 15000) (or protected (= h 0)) (distinct step 2)))
(check-sat)
(pop)
; Each re-arm gives precisely the current capacity in full windows.
(push)
(assert (and (= step 2) (or (< left 1) (> left 15000) (distinct (+ left h) 15000))))
(check-sat)
(pop)
; A continuous request that no longer trims and feeds another "left" windows
; cannot obtain another deferral (includes delayed delivery and exact equality).
(declare-const past Int)
(push)
(assert (and (= step 2) (>= past left) (< (+ h past) 15000)))
(check-sat)
(pop)
(push)
(assert (and valid (not edit) protected (>= h 15000) (distinct step 3)))
(check-sat)
(pop)
; Automatic timer cuts use only positive acknowledged counts within the limit.
(push)
(assert (and (= step 4) (or protected (< h 1) (> h 15000))))
(check-sat)
(pop)
; Original suffix identities are preserved for all q,p and origins. The next
; stream begins at base+end. Unlike resetMeter, stale callbacks don't increase.
(define-fun end () Int (* h 320))
(define-fun copied () Int (- total end))
(declare-const j Int)
(push)
(assert (and (= step 4) (or (distinct (div copied 320) q) (distinct (mod copied 320) p)
  (distinct (+ base total) (+ base end copied))
  (and (<= 0 j) (< j copied) (or (< (+ end j) end) (>= (+ end j) total))))))
(check-sat)
(pop)
; Inductive step for one pending callback plus arbitrary additional PCM.
(declare-const appended Int)
(push)
(assert (and (= step 4) (> q 0) (>= appended 0)
  (or (distinct (div (+ (- copied 320) appended) 320)
                (+ (- q 1) (div (+ p appended) 320)))
      (distinct (mod (+ (- copied 320) appended) 320) (mod (+ p appended) 320)))))
(check-sat)
(pop)
; A stalled UI can wake too late. The independent hard cap inside nextTurn
; prevents an oversized automatic handoff even if called outside this timer.
(define-fun admitted () Bool (and (> end 0) (<= end total) (<= end 4800000)))
(push)
(assert (and admitted (> h 15000)))
(check-sat)
(pop)
; Counterexample to unconditional wall-clock liveness. A post-meter level
; continuously between 0.12 and 0.19 sets recent without starting a voice.
; trimWaitingAudio removes 51 windows on each transition from 201 to 150.
; At 15,000 the remaining 159 and another 14,841 yield the same next state.
(push)
(assert (and valid (not edit) recent (not voice) (= h (+ 150 (mod (- 15000 150) 51)))
             (= h 159) (= step 2) (= left 14841)))
(assert (= h (+ 150 (mod (- (+ h left) 150) 51))))
(check-sat)
(pop)
