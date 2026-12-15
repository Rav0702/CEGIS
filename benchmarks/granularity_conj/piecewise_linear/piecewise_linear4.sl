(set-logic LIA)

(synth-fun pwlinear ((x Int)) Int
  ((Start Int) (CondExpr Bool))
  ((Start Int (x 2 3 8 9 10 20 30 (ite CondExpr Start Start) (+ Start Start) (- Start Start)))
   (CondExpr Bool ((< Start Start) (<= Start Start) (> Start Start) (>= Start Start))))
)

(declare-var x Int)

(constraint (and (=> (< x 10) (= (pwlinear x) (+ x 8))) (=> (and (>= x 10) (< x 20)) (= (pwlinear x) (+ x 2))) (=> (and (>= x 20) (< x 30)) (= (pwlinear x) (+ x 9))) (=> (>= x 30) (= (pwlinear x) (+ x 3)))))

(check-synth)
