(set-logic LIA)

(synth-fun pwlinear ((x Int)) Int
  ((Start Int) (CondExpr Bool))
  ((Start Int (x 2 3 4 5 8 9 10 11 20 30 40 50 60 70 (ite CondExpr Start Start) (+ Start Start) (- Start Start)))
   (CondExpr Bool ((< Start Start) (<= Start Start) (> Start Start) (>= Start Start))))
)

(declare-var x Int)

(constraint (=> (< x 10) (= (pwlinear x) (+ x 8))))
(constraint (=> (and (>= x 10) (< x 20)) (= (pwlinear x) (+ x 2))))
(constraint (=> (and (>= x 20) (< x 30)) (= (pwlinear x) (+ x 9))))
(constraint (=> (and (>= x 30) (< x 40)) (= (pwlinear x) (+ x 3))))
(constraint (=> (and (>= x 40) (< x 50)) (= (pwlinear x) (+ x 10))))
(constraint (=> (and (>= x 50) (< x 60)) (= (pwlinear x) (+ x 4))))
(constraint (=> (and (>= x 60) (< x 70)) (= (pwlinear x) (+ x 11))))
(constraint (=> (>= x 70) (= (pwlinear x) (+ x 5))))

(check-synth)
