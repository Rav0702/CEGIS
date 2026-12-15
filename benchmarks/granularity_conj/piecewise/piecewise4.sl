(set-logic LIA)

(synth-fun piecewise ((x Int)) Int
  ((Start Int) (CondExpr Bool))
  ((Start Int (x 2 3 8 9 10 20 30 (ite CondExpr Start Start)))
   (CondExpr Bool ((< Start Start) (<= Start Start) (> Start Start) (>= Start Start))))
)

(declare-var x Int)

(constraint (and (=> (< x 10) (= (piecewise x) 8)) (=> (and (>= x 10) (< x 20)) (= (piecewise x) 2)) (=> (and (>= x 20) (< x 30)) (= (piecewise x) 9)) (=> (>= x 30) (= (piecewise x) 3))))

(check-synth)
