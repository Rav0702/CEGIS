(set-logic LIA)

(synth-fun piecewise ((x Int)) Int
  ((Start Int) (CondExpr Bool))
  ((Start Int (x 2 3 4 5 8 9 10 11 20 30 40 50 60 70 (ite CondExpr Start Start)))
   (CondExpr Bool ((< Start Start) (<= Start Start) (> Start Start) (>= Start Start))))
)

(declare-var x Int)

(constraint (and (=> (< x 10) (= (piecewise x) 8)) (=> (and (>= x 10) (< x 20)) (= (piecewise x) 2)) (=> (and (>= x 20) (< x 30)) (= (piecewise x) 9)) (=> (and (>= x 30) (< x 40)) (= (piecewise x) 3)) (=> (and (>= x 40) (< x 50)) (= (piecewise x) 10)) (=> (and (>= x 50) (< x 60)) (= (piecewise x) 4)) (=> (and (>= x 60) (< x 70)) (= (piecewise x) 11)) (=> (>= x 70) (= (piecewise x) 5))))

(check-synth)
