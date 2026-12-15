(set-logic LIA)

(synth-fun findIdx ((x0 Int) (x1 Int) (x2 Int) (x3 Int) (x4 Int) (x5 Int) (x6 Int) (x7 Int) (x8 Int) (x9 Int) (x10 Int) (x11 Int) (x12 Int) (x13 Int) (x14 Int) (k Int)) Int
  ((Start Int) (CondExpr Bool))
  ((Start Int (x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 (ite CondExpr Start Start)))
   (CondExpr Bool ((< Start Start) (<= Start Start) (> Start Start) (>= Start Start))))
)

(declare-var x0 Int)
(declare-var x1 Int)
(declare-var x2 Int)
(declare-var x3 Int)
(declare-var x4 Int)
(declare-var x5 Int)
(declare-var x6 Int)
(declare-var x7 Int)
(declare-var x8 Int)
(declare-var x9 Int)
(declare-var x10 Int)
(declare-var x11 Int)
(declare-var x12 Int)
(declare-var x13 Int)
(declare-var x14 Int)
(declare-var k Int)

(constraint (and (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (< k x0)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 0)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x0) (< k x1)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 1)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x1) (< k x2)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 2)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x2) (< k x3)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 3)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x3) (< k x4)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 4)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x4) (< k x5)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 5)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x5) (< k x6)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 6)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x6) (< k x7)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 7)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x7) (< k x8)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 8)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x8) (< k x9)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 9)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x9) (< k x10)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 10)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x10) (< k x11)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 11)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x11) (< k x12)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 12)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x12) (< k x13)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 13)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x13) (< k x14)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 14)) (=> (and (< x0 x1) (< x1 x2) (< x2 x3) (< x3 x4) (< x4 x5) (< x5 x6) (< x6 x7) (< x7 x8) (< x8 x9) (< x9 x10) (< x10 x11) (< x11 x12) (< x12 x13) (< x13 x14) (> k x14)) (= (findIdx x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 k) 15))))

(check-synth)
