; Live Session final gate. pass=1, withhold=0, stale=-1, retired=-2.
; Latch kinds 0 none, 1 requiresCurrentTarget, 2 edit before app change.
; Routes 0 safety, 1 neither, 2 target only, 3 both, 4 edit only.
; onset milliseconds <0 models absent. Generations and epochs do not wrap.
(set-logic QF_LIA)
(define-fun effective ((k Int)(owner Int)(expected Int)(g Int)(p Int)) Int
  (ite (and (= owner g) (= expected p)) k 0))
(define-fun dependent ((k Int)(route Int)) Bool
  (or (and (= k 1) (or (= route 2) (= route 3)))
      (and (= k 2) (or (= route 3) (= route 4)))))
(define-fun gate ((live Bool)(k Int)(auto Bool)(route Int)(ms Int)(cap Int)(now Int)) Int
  (ite (not live) (- 2)
  (ite (and (not (= cap now)) (not (= route 0))) (- 1)
  (ite (and auto (<= 0 ms) (< ms 2250) (dependent k route)) 0 1))))
; write=-1 preserves raw state at its OLD part, not necessarily effective at q.
(define-fun write ((r Int)(auto Bool)(cap Int)(marker Int)(k Int)) Int
  (ite (= r 1) 0
  (ite (= r 0) 2
  (ite (and (= r (- 1)) auto)
       (ite (not (= marker cap)) 1 (ite (= k 2) 2 (- 1))) (- 1)))))
(define-fun changed ((w Int)(old Int)(new Int)) Int
  (ite (< w 0) old (ite (= w 0) (- 1) new)))
(define-fun advance ((r Int)(now Int)) Int (ite (= r 0) (+ now 1) now))
(define-fun mark ((r Int)(m Int)(cap Int)) Int (ite (= r 0) cap m))

; A pre-cancel, B pre/post, C concurrent, D fresh. Same listener and adjacent
; parts. In this trace every step writes a new latch, checked below.
(declare-const e Int)
(declare-const b Int)
(declare-const h Int)
(assert (> e 0))
(assert (or (= b e) (= (+ b 1) e)))
(assert (and (<= 0 h) (<= h 112)))
(define-fun A () Int (gate true 0 true 1 0 (- e 1) e))
(define-fun latch () Int (write A true (- e 1) (- 1) 0))
(define-fun B () Int (gate true latch true 2 (* 20 h) b e))
(define-fun marker () Int (mark B (- 1) b))
(define-fun nowC () Int (advance B e))
(define-fun kC () Int (write B true b (- 1) latch))
(define-fun C () Int (gate true kC true 2 (* 20 h) e nowC))
(define-fun nowD () Int (advance C nowC))
(define-fun kD () Int (write C true e marker kC))
(define-fun D () Int (gate true kD true 2 0 nowD nowD))
(define-fun editD () Int (gate true kD true 3 0 nowD nowD))
(define-fun prior () Int (gate true 0 true 2 (* 20 h) b e))
(push)
(assert (and (= e 17) (= b e) (= h 0)))
(check-sat)
(get-value (prior A B C D editD nowD))
(pop)
(push)
(assert (or (= A 1) (= B 1) (= C 1)))
(check-sat)
(pop)
(push)
(assert (not (and (= latch 1) (> kC 0) (= kD 2) (= A (- 1)) (= (+ B C) (- 1))
                  (= nowD (+ e 1)) (= D 1) (= editD 0))))
(check-sat)
(pop)
(push)
(assert (and (= e 17) (= b 16) (= h 112)))
(check-sat)
(get-value (A B C D editD nowD))
(pop)
(define-fun noRevoke () Int (gate true kC true 2 0 e e))
(define-fun noMarker () Int (gate true (write C true e (- 1) kC) true 2 0 nowD nowD))
(push)
(assert (and (= e 17) (= b 17) (= h 0)))
(check-sat)
(get-value (B C noRevoke D noMarker))
(pop)

; One arbitrary step. q can skip a preview counter. I is indexed by the
; stale epoch c, listener g and expected next part p, rather than a depth.
(declare-const g Int)
(declare-const p Int)
(declare-const q Int)
(declare-const c Int)
(declare-const k Int)
(declare-const owner Int)
(declare-const expected Int)
(declare-const m Int)
(declare-const now Int)
(declare-const route Int)
(declare-const ms Int)
(declare-const auto Bool)
(declare-const cap Int)
(assert (and (>= g 0) (>= p 0) (> q p) (>= c 0) (>= cap 0) (>= now 0)
             (<= 0 k) (<= k 2) (<= 0 route) (<= route 4)))
(define-fun inv ((kind Int)(o Int)(x Int)(marker0 Int)(epoch Int)(part Int)) Bool
  (and (= kind 2) (= o g) (= x part) (= marker0 c) (= epoch (+ c 1))))
(define-fun active () Int (effective k owner expected g p))
(define-fun r () Int (gate true active auto route ms cap now))
(define-fun w () Int (write r auto cap m active))
(define-fun post () Bool
  (inv (ite (< w 0) k w) (changed w owner g) (changed w expected q)
       (mark r m cap) (advance r now) q))
; Base: any actual withholding, including another withheld fresh edit.
(push)
(assert (and (= cap c) (= r 0) (not post)))
(check-sat)
(pop)
; Step: arbitrary contiguous stale automatic follower captured at c.
(push)
(assert (and (inv k owner expected m now p) (= cap c) auto (not (= route 0))))
(push)
(assert (not (and (= r (- 1)) post)))
(check-sat)
(pop)
; Mutation: omitting the stale forward preserves expected=p, not q.
(define-fun oldEdit () Int (gate true (effective k owner expected g q) true 3 0 now now))
(define-fun newEdit () Int (gate true (effective w (changed w owner g) (changed w expected q) g q)
                                 true 3 0 now now))
(assert (and (= c 17) (= g 2) (= p 3) (= q 5) (= route 1) (= ms 3500)))
(check-sat)
(get-value (p q r oldEdit newEdit))
(pop)
; Fresh edit must be withheld and establish the next epoch's base.
(push)
(assert (and (inv k owner expected m now p) (= cap now) auto
             (or (= route 3) (= route 4)) (<= 0 ms) (< ms 2250)))
(assert (not (and (= r 0) (= w 2) (= (mark r m cap) now)
                  (= (advance r now) (+ now 1)))))
(check-sat)
(pop)
; Different stale epoch re-arms the full predicate. Same-marker mismatches
; may not move an unrelated latch to q.
(push)
(assert (and auto (not (= route 0)) (not (= cap now))))
(assert (or (and (not (= cap m)) (not (= w 1)))
            (and (= cap m) (not (= active 2)) (not (= w (- 1))))))
(check-sat)
(pop)
; Safety, retired listener, fresh manual, explicit, wrong owner/part or expiry.
(push)
(assert (or (not (= 1 (gate true active auto 0 ms cap now)))
            (not (= (- 2) (gate false active auto route ms cap now)))
            (and (= cap now) (or (not auto) (= route 1) (not (= owner g))
                                 (not (= expected p)) (< ms 0) (>= ms 2250)
                                 (and (= k 2) (= route 2)))
                 (not (= r 1)))))
(check-sat)
(pop)
(define-fun before () Int (gate true 1 true 2 2240 e e))
(define-fun after () Int (gate true 1 true 2 2260 e e))
(define-fun skipped () Int (gate true (effective 1 g p g q) true 2 0 e e))
(push)
(check-sat)
(get-value (before after skipped))
(pop)

; Handoff ownership: UUIDs abstracted as nonnegative distinct integers.
; id=-1 means no owner. Failure is the only event modeled here that arms
; a new latch, and it uses the current segment, not the issue segment.
(define-fun track ((priorID Int)(id Int)(automatic Bool)(destination Bool)) Int
  (ite (not automatic) (- 1) (ite destination id priorID)))
(define-fun matches ((id Int)(token Int)(failed Int)) Bool
  (and (>= id 0) (= id failed) (= token g)))
(define-fun consume ((id Int)(token Int)(failed Int)) Int
  (ite (matches id token failed) (- 1) id))
(declare-const aID Int)
(declare-const bID Int)
(assert (and (>= aID 0) (>= bID 0) (distinct aID bID)))
(define-fun kept () Int (track aID bID true false))
(define-fun replaced () Int (track aID bID true true))
(define-fun afterA () Int (consume replaced g aID))
(push)
(assert (or (not (matches kept g aID)) (matches replaced g aID)
            (not (matches afterA g bID)) (matches (consume afterA g bID) g bID)
            (matches (track aID bID false true) g aID)
            (and (not (= owner g)) (matches kept owner aID))))
(check-sat)
(pop)
(define-fun firstEdit ((id Int)(atPart Int)) Int
  (gate true (effective (ite (matches id g aID) 1 0) g atPart g q) true 3 0 now now))
(define-fun lostID () Int (firstEdit (- 1) q))
(define-fun oldPart () Int (firstEdit kept p))
(define-fun currentPart () Int (firstEdit kept q))
(push)
(assert (and (= p 3) (= q 7)))
(check-sat)
(get-value (p q lostID oldPart currentPart))
(pop)
