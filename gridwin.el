;;; gridwin.el --- Janelas em grade balanceada e layout mestre, estilo tiling WM  -*- lexical-binding: t; -*-

;; Version: 0.1
;; Package-Requires: ((emacs "27.1"))
;; Keywords: frames, convenience

;;; Commentary:

;; Rearranja todas as janelas de um frame usando tanto o espaço
;; horizontal quanto o vertical, em vez de empilhar N janelas
;; estreitas lado a lado.
;;
;; Layouts:
;;
;;   grid    Grade balanceada.  Testa todas as combinações de linhas x
;;           colunas (com linhas/colunas de tamanhos diferentes quando N
;;           não fecha uma grade perfeita) e escolhe a que deixa as
;;           células mais próximas da proporção `gridwin-aspect-ratio'.
;;           8 janelas num monitor 16:9 viram 2 linhas x 4 colunas.
;;
;;   bsp     Divisão binária recursiva: corta o retângulo ao meio no
;;           lado mais comprido, depois corta cada metade, e assim por
;;           diante.  Cada parte recebe área proporcional ao número de
;;           janelas que vai conter.
;;
;;   master  Uma janela principal grande no canto superior esquerdo e
;;           as demais em "L" pela borda direita e pela borda inferior.
;;
;; As janelas formam um anel: no layout master, a ordem é a principal,
;; depois a coluna da direita de cima para baixo, depois a faixa de
;; baixo da direita para a esquerda.  `gridwin-cycle' gira os buffers
;; por esse anel, de modo que o próximo buffer vai para a janela
;; principal, como o "rotate" de um tiling window manager.
;;
;; Comandos principais:
;;
;;   `gridwin-arrange'         grade balanceada (C-u pergunta o frame)
;;   `gridwin-master'          layout mestre    (C-u pergunta o frame)
;;   `gridwin-toggle-layout'   alterna entre os dois
;;   `gridwin-cycle'           próximo buffer vai para a janela principal
;;   `gridwin-cycle-backward'  idem, no sentido contrário
;;   `gridwin-promote'         joga a janela selecionada para a principal
;;   `gridwin-focus-next'      move o foco pelo anel (sem mexer em buffers)
;;   `gridwin-master-grow'     aumenta/diminui a janela principal
;;   `gridwin-new-window'      acrescenta uma janela e refaz o layout
;;   `gridwin-delete-window'   remove a janela selecionada e refaz o layout
;;
;; Instalação:
;;
;;   (require 'gridwin)
;;   (keymap-global-set "C-c w" gridwin-command-map) ; Emacs 29+
;;   ;; ou: (global-set-key (kbd "C-c w") gridwin-command-map)
;;   (repeat-mode 1)   ; opcional: C-c w n n n ... para ciclar
;;
;; Teclas em `gridwin-command-map' (com `repeat-mode', as da segunda
;; linha continuam valendo sem o prefixo):
;;
;;   g grade      m mestre      SPC alterna   c nova janela   x remove
;;   n/p ciclar   j/k foco      RET promove   l/h aumenta/diminui a principal
;;
;; As side windows (`display-buffer-in-side-window') ficam onde estão;
;; só a área principal do frame é rearranjada.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

;;;; Opções

(defgroup gridwin nil
  "Janelas em grade balanceada e layout mestre."
  :group 'windows
  :prefix "gridwin-")

(defcustom gridwin-aspect-ratio 1.0
  "Proporção ideal (largura / altura) de cada janela, em unidades visuais.
1.0 busca janelas \"quadradas\" na tela.  Valores maiores, como 1.6,
favorecem janelas mais largas (bom para código com linhas longas)."
  :type 'number)

(defcustom gridwin-uniformity-weight 1.0
  "Peso dado a janelas de tamanhos parecidos na escolha do layout.
0 considera só a proporção de cada janela; valores maiores preferem
grades regulares (por exemplo 3x4 para 12 janelas) e, no layout
mestre, janelinhas de tamanhos iguais nas duas bordas."
  :type 'number)

(defcustom gridwin-balanced-layout 'grid
  "Algoritmo usado por `gridwin-arrange'.
`grid' monta linhas e colunas alinhadas; `bsp' faz divisões
binárias recursivas, cortando sempre o lado mais comprido."
  :type '(choice (const :tag "Grade alinhada" grid)
                 (const :tag "Divisão binária recursiva" bsp)))

(defcustom gridwin-master-fraction 0.6
  "Fração da largura e da altura do frame ocupada pela janela principal."
  :type 'number)

(defcustom gridwin-master-step 0.05
  "Quanto `gridwin-master-grow' e `gridwin-master-shrink' alteram a fração."
  :type 'number)

(defcustom gridwin-tty-char-ratio 2.0
  "Altura / largura aproximada de uma célula de caractere no terminal.
Em frames de terminal um \"pixel\" é um caractere, que costuma ser
duas vezes mais alto do que largo; este fator corrige as proporções."
  :type 'number)

;;;; Estado de uma janela

(cl-defstruct (gridwin--state (:constructor gridwin--state-make)
                              (:copier nil))
  "O que uma janela mostra, para recriá-la noutro lugar."
  buffer start point hscroll vscroll dedicated prev next)

(defun gridwin--copy-buffer-history (entries)
  "Copia ENTRIES (formato de `window-prev-buffers') com marcadores novos."
  (delq nil
        (mapcar (lambda (e)
                  (when (buffer-live-p (nth 0 e))
                    (list (nth 0 e)
                          (copy-marker (nth 1 e))
                          (copy-marker (nth 2 e)))))
                entries)))

(defun gridwin--capture (window)
  "Captura o estado de WINDOW."
  (gridwin--state-make
   :buffer (window-buffer window)
   :start (window-start window)
   :point (window-point window)
   :hscroll (window-hscroll window)
   :vscroll (window-vscroll window t)
   :dedicated (window-dedicated-p window)
   :prev (gridwin--copy-buffer-history (window-prev-buffers window))
   :next (cl-remove-if-not #'buffer-live-p (window-next-buffers window))))

(defun gridwin--apply (state window)
  "Faz WINDOW mostrar o que está descrito em STATE."
  (set-window-dedicated-p window nil)
  (set-window-buffer window (gridwin--state-buffer state))
  (when-let ((start (gridwin--state-start state)))
    ;; NOFORCE: se o ponto não couber a partir daqui (a janela pode
    ;; ter encolhido), o redisplay escolhe outro início.
    (set-window-start window start t))
  (when-let ((point (gridwin--state-point state)))
    (set-window-point window point))
  (set-window-hscroll window (or (gridwin--state-hscroll state) 0))
  (when-let ((vscroll (gridwin--state-vscroll state)))
    (set-window-vscroll window vscroll t))
  ;; Depois de `set-window-buffer', que mexe no histórico.
  (set-window-prev-buffers window (gridwin--state-prev state))
  (set-window-next-buffers window (gridwin--state-next state))
  (set-window-dedicated-p window (gridwin--state-dedicated state)))

;;;; Especificação de layout
;;
;; Uma SPEC é:
;;   - um inteiro I: uma janela folha, que vai receber o I-ésimo estado;
;;   - (:columns (PESO . SPEC) ...): filhos lado a lado;
;;   - (:rows (PESO . SPEC) ...): filhos empilhados.
;; O tamanho de cada filho é proporcional ao seu PESO.

(defun gridwin--strip (direction indices)
  "SPEC de uma faixa DIRECTION com folhas INDICES de pesos iguais."
  (cons direction (mapcar (lambda (i) (cons 1 i)) indices)))

(defun gridwin--normalize (spec)
  "Simplifica SPEC.
Nós com um só filho viram o próprio filho, e nós aninhados na mesma
direção são achatados (com os pesos reescalados), para que cada
combinação de janelas do Emacs corresponda a um nó."
  (if (integerp spec)
      spec
    (let* ((direction (car spec))
           (kids
            (mapcan
             (lambda (kid)
               (let ((sub (gridwin--normalize (cdr kid))))
                 (if (and (consp sub) (eq (car sub) direction))
                     (let ((total (apply #'+ (mapcar #'car (cdr sub)))))
                       (mapcar (lambda (k)
                                 (cons (* (car kid) (/ (float (car k)) total))
                                       (cdr k)))
                               (cdr sub)))
                   (list (cons (car kid) sub)))))
             (cdr spec))))
      (if (cdr kids)
          (cons direction kids)
        (cdr (car kids))))))

(defun gridwin--cells (spec width height)
  "Folhas de SPEC num retângulo WIDTH x HEIGHT, como (ÍNDICE W H)."
  (if (integerp spec)
      (list (list spec width height))
    (let ((columns (eq (car spec) :columns))
          (total (float (apply #'+ (mapcar #'car (cdr spec))))))
      (mapcan (lambda (kid)
                (let ((f (/ (car kid) total)))
                  (gridwin--cells (cdr kid)
                                  (if columns (* width f) width)
                                  (if columns height (* height f)))))
              (cdr spec)))))

(defun gridwin--score (spec width height min-width min-height &optional free)
  "Nota de SPEC num retângulo WIDTH x HEIGHT (menor é melhor).
Soma dois termos:
- o desvio médio da proporção de cada janela em relação a
  `gridwin-aspect-ratio', medido como |log(proporção / ideal)|, para
  que \"2x larga demais\" e \"2x alta demais\" pesem igual;
- `gridwin-uniformity-weight' vezes o desvio médio de log(área), para
  que as janelas fiquem parecidas entre si.  As folhas cujos índices
  estão em FREE (a janela principal) ficam fora deste termo.
Retorna nil se alguma janela ficar menor que MIN-WIDTH x MIN-HEIGHT."
  (let ((cells (gridwin--cells spec width height)))
    (unless (cl-some (lambda (c) (or (< (nth 1 c) min-width)
                                     (< (nth 2 c) min-height)))
                     cells)
      (let* ((shape (cl-loop for (_ w h) in cells
                             sum (abs (log (/ w h gridwin-aspect-ratio)))))
             (areas (cl-loop for (i w h) in cells
                             unless (memq i free) collect (log (* w h))))
             (count (max 1 (length areas)))
             (mean (/ (apply #'+ areas) count))
             (spread (cl-loop for a in areas sum (abs (- a mean)))))
        (+ (/ shape (length cells))
           (* gridwin-uniformity-weight (/ spread count)))))))

(defun gridwin--best (candidates width height min-width min-height
                                 &optional free)
  "A SPEC de CANDIDATES com menor `gridwin--score'.
WIDTH, HEIGHT, MIN-WIDTH, MIN-HEIGHT e FREE são repassados a ele."
  (let (best best-score)
    (dolist (spec candidates)
      (let ((score (gridwin--score spec width height min-width min-height
                                   free)))
        (when (and score (or (null best-score) (< score best-score)))
          (setq best spec best-score score))))
    (or best
        (user-error "gridwin: não há espaço para tantas janelas neste frame"))))

(defun gridwin--distribute (n k)
  "Reparte N janelas em K faixas o mais igual possível.
As faixas que recebem uma janela a mais ficam por último, de modo que
as primeiras janelas (as do canto superior esquerdo) ficam maiores."
  (let ((base (/ n k)) (extra (% n k)))
    (cl-loop for i below k
             collect (if (< i (- k extra)) base (1+ base)))))

(defun gridwin--grid-candidates (n width height min-width min-height)
  "Grades para N janelas em WIDTH x HEIGHT: K faixas de linhas ou colunas.
Pula de cara as que deixariam janelas menores que MIN-WIDTH x MIN-HEIGHT."
  (cl-loop
   for major in '(:rows :columns)
   for minor = (if (eq major :rows) :columns :rows)
   for across = (if (eq major :rows) height width)
   for along = (if (eq major :rows) width height)
   for min-across = (if (eq major :rows) min-height min-width)
   for min-along = (if (eq major :rows) min-width min-height)
   append
   (cl-loop for k from 1 to n
            while (>= (/ across k) min-across)
            when (>= (/ along (ceiling n k)) min-along)
            collect
            (let ((next 0))
              (cons major
                    (mapcar (lambda (count)
                              (prog1 (cons 1 (gridwin--strip
                                              minor
                                              (number-sequence
                                               next (+ next count -1))))
                                (setq next (+ next count))))
                            (gridwin--distribute n k)))))))

(defun gridwin--bsp (n width height &optional offset)
  "SPEC de divisão binária recursiva para N janelas em WIDTH x HEIGHT.
OFFSET é o índice da primeira folha."
  (let ((offset (or offset 0)))
    (if (= n 1)
        offset
      (let* ((n1 (/ n 2))
             (n2 (- n n1))
             (f (/ n1 (float n)))
             (columns (> (/ width height) gridwin-aspect-ratio)))
        (if columns
            (list :columns
                  (cons n1 (gridwin--bsp n1 (* width f) height offset))
                  (cons n2 (gridwin--bsp n2 (* width (- 1 f)) height
                                         (+ offset n1))))
          (list :rows
                (cons n1 (gridwin--bsp n1 width (* height f) offset))
                (cons n2 (gridwin--bsp n2 width (* height (- 1 f))
                                       (+ offset n1)))))))))

(defun gridwin--master-candidates (n fraction)
  "Layouts mestre para N janelas com a principal ocupando FRACTION.
A principal é a folha 0.  As outras se dividem entre uma coluna à
direita (índices 1..KR, de cima para baixo) e uma faixa embaixo, com
os índices seguintes da direita para a esquerda, formando um anel
contínuo em volta da principal.  O canto inferior direito pode
pertencer à coluna ou à faixa; os dois casos são candidatos.
Com três ou mais janelas além da principal, as duas bordas são
sempre usadas, formando o L."
  (if (= n 1)
      (list 0)
    (let ((f fraction) (g (- 1 fraction))
          (both (>= n 4)))
      (cl-loop
       for kr from (if both 1 0) to (if both (- n 2) (1- n))
       for kb = (- n 1 kr)
       for right = (gridwin--strip :rows (number-sequence 1 kr))
       for bottom = (gridwin--strip :columns
                                    (reverse (number-sequence (1+ kr) (1- n))))
       append
       (cond
        ((= kb 0) (list `(:columns (,f . 0) (,g . ,right))))
        ((= kr 0) (list `(:rows (,f . 0) (,g . ,bottom))))
        (t (list
            ;; Coluna da direita com a altura toda.
            `(:columns (,f . (:rows (,f . 0) (,g . ,bottom)))
                       (,g . ,right))
            ;; Faixa de baixo com a largura toda.
            `(:rows (,f . (:columns (,f . 0) (,g . ,right)))
                    (,g . ,bottom)))))))))

;;;; Montagem das janelas

(defun gridwin--realize (window spec &optional isolate)
  "Divide WINDOW conforme SPEC e retorna uma alist (ÍNDICE . JANELA).
Com ISOLATE, a primeira divisão cria uma combinação nova, separada das
irmãs de WINDOW (por exemplo, side windows)."
  (if (integerp spec)
      (list (cons spec window))
    (let* ((horizontal (eq (car spec) :columns))
           (side (if horizontal 'right 'below))
           (kids (cdr spec))
           (remaining (float (apply #'+ (mapcar #'car kids))))
           (current window)
           pairs)
      ;; Primeiro todas as divisões deste nível, para que os filhos
      ;; fiquem numa única combinação; depois, a recursão.
      (while (cdr kids)
        (let* ((weight (caar kids))
               (size (round (* (window-size current horizontal t)
                               (/ weight remaining))))
               (new (let ((window-combination-limit
                           (and isolate (null pairs))))
                      (split-window current size side t))))
          (push (cons current (cdar kids)) pairs)
          (setq current new
                remaining (- remaining weight)
                kids (cdr kids))))
      (push (cons current (cdar kids)) pairs)
      (mapcan (lambda (p) (gridwin--realize (car p) (cdr p)))
              (nreverse pairs)))))

(defun gridwin--visual-size (window)
  "Tamanho de WINDOW como (LARGURA . ALTURA) em unidades visuais."
  (let ((ratio (if (display-graphic-p (window-frame window))
                   1.0
                 gridwin-tty-char-ratio)))
    (cons (float (window-pixel-width window))
          (* ratio (window-pixel-height window)))))

(defun gridwin--spec (layout n area sample)
  "SPEC para LAYOUT com N janelas na janela AREA.
SAMPLE é uma janela viva usada para estimar o tamanho mínimo."
  (let* ((size (gridwin--visual-size area))
         (w (car size)) (h (cdr size))
         (ratio (/ h (window-pixel-height area)))
         (min-w (window-min-size sample t nil t))
         (min-h (* ratio (window-min-size sample nil nil t))))
    (when (> n (* (floor w min-w) (floor h min-h)))
      (user-error "gridwin: não há espaço para %d janelas neste frame" n))
    (pcase layout
      ('grid (gridwin--best (gridwin--grid-candidates n w h min-w min-h)
                            w h min-w min-h))
      ('bsp (gridwin--best (list (gridwin--bsp n w h)) w h min-w min-h))
      ('master (gridwin--best
                (gridwin--master-candidates
                 n (gridwin--master-fraction (window-frame area)))
                w h min-w min-h '(0)))
      (_ (error "gridwin: layout desconhecido: %S" layout)))))

(defun gridwin--select (frame window)
  "Seleciona WINDOW em FRAME, sem roubar o foco se FRAME não for o atual."
  (if (eq frame (selected-frame))
      (select-window window)
    (set-frame-selected-window frame window)))

(defun gridwin--layout (frame states layout &optional select)
  "Recria a área principal de FRAME com uma janela para cada STATES.
LAYOUT é `grid', `bsp' ou `master'.  SELECT é o índice do estado
cuja janela fica selecionada.  Se algo der errado, a configuração
anterior é restaurada.  Retorna as janelas novas, na ordem do anel."
  (let* ((windows (gridwin--windows frame))
         (first (car windows))
         (main (window-main-window frame))
         (config (current-window-configuration frame))
         (scratch (get-buffer-create " *gridwin*"))
         (n (length states))
         ring)
    (unwind-protect
        (condition-case err
            (let ((ignore-window-parameters t)
                  (window-combination-resize nil)
                  (window-combination-limit nil))
              ;; Um buffer neutro enquanto dividimos, para que nada
              ;; como `window-size-fixed' atrapalhe.
              (set-window-dedicated-p first nil)
              (set-window-buffer first scratch)
              (set-window-parameter first 'window-preserved-size nil)
              (set-window-parameter first 'window-atom nil)
              (let ((spec (gridwin--normalize
                           (gridwin--spec layout n main first))))
                (unless (eq first main)
                  (delete-other-windows-internal first main))
                (let ((placed (gridwin--realize first spec t)))
                  (setq ring (mapcar (lambda (i) (cdr (assq i placed)))
                                     (number-sequence 0 (1- n))))))
              (cl-loop for state in states
                       for window in ring
                       for i from 0
                       do (gridwin--apply state window)
                          (set-window-parameter window 'gridwin-index i))
              (set-frame-parameter frame 'gridwin-layout layout)
              (gridwin--select frame (nth (min (or select 0) (1- n)) ring)))
          (error
           (set-window-configuration config (not (eq frame (selected-frame))))
           (if (eq (car err) 'user-error)
               (signal (car err) (cdr err))
             (user-error "gridwin: não foi possível montar o layout: %s"
                         (error-message-string err)))))
      (kill-buffer scratch))
    ring))

;;;; O anel de janelas

(defun gridwin--windows (frame)
  "Janelas vivas da área principal de FRAME (sem side windows)."
  (cl-remove-if (lambda (w) (window-parameter w 'window-side))
                (window-list frame 'nomini (frame-first-window frame))))

(defun gridwin--ring (frame)
  "Janelas da área principal de FRAME na ordem do anel.
A ordem vem do índice gravado pelo último layout.  Uma janela sem
índice (criada depois, com \\[split-window-below] por exemplo) entra
logo depois da janela que a precede na ordem do Emacs, que é a janela
de onde ela foi dividida."
  (let ((key -1.0) (seq 0) keyed)
    (dolist (w (gridwin--windows frame))
      (let ((index (window-parameter w 'gridwin-index)))
        (setq key (if (integerp index) (float index) (+ key 0.001)))
        (push (list key (cl-incf seq) w) keyed)))
    (mapcar #'cl-third
            (sort keyed (lambda (a b)
                          (or (< (car a) (car b))
                              (and (= (car a) (car b))
                                   (< (cadr a) (cadr b)))))))))

(defun gridwin--master-fraction (frame)
  "Fração da janela principal em FRAME."
  (or (frame-parameter frame 'gridwin-master-fraction)
      gridwin-master-fraction))

(defun gridwin--current-layout (frame)
  "Último layout aplicado em FRAME, ou `gridwin-balanced-layout'."
  (or (frame-parameter frame 'gridwin-layout) gridwin-balanced-layout))

(defun gridwin--relayout (frame layout &optional states select)
  "Aplica LAYOUT em FRAME.
Sem STATES, usa as janelas atuais na ordem do anel e mantém a seleção."
  (let* ((frame (window-normalize-frame frame))
         (ring (gridwin--ring frame)))
    (gridwin--layout frame
                     (or states (mapcar #'gridwin--capture ring))
                     layout
                     (or select
                         (cl-position (frame-selected-window frame) ring)
                         0))))

(defun gridwin--read-frame (ask)
  "Retorna o frame atual, ou pergunta qual se ASK for não-nil."
  (if (not ask)
      (selected-frame)
    (let* ((frames (cl-remove-if (lambda (f) (or (not (frame-visible-p f))
                                                 (frame-parent f)))
                                 (frame-list)))
           (i 0)
           (alist (mapcar (lambda (f)
                            (cl-incf i)
                            (cons (format "%d: %s  (%d janelas)" i
                                          (frame-parameter f 'name)
                                          (length (gridwin--windows f)))
                                  f))
                          frames)))
      (cdr (assoc (completing-read "Frame: " alist nil t) alist)))))

(defun gridwin--ring-or-error ()
  "O anel do frame atual e a posição da janela selecionada nele."
  (let* ((ring (gridwin--ring (selected-frame)))
         (pos (cl-position (selected-window) ring)))
    (unless pos
      (user-error "gridwin: a janela selecionada não faz parte do layout"))
    (cons ring pos)))

;;;; Comandos

;;;###autoload
(defun gridwin-arrange (&optional frame)
  "Rearranja as janelas de FRAME numa grade balanceada.
Usa o algoritmo de `gridwin-balanced-layout'.  Com \\[universal-argument],
pergunta qual frame."
  (interactive (list (gridwin--read-frame current-prefix-arg)))
  (gridwin--relayout frame gridwin-balanced-layout))

;;;###autoload
(defun gridwin-master (&optional frame)
  "Rearranja FRAME com uma janela principal grande no canto superior esquerdo.
As outras ficam em L pela borda direita e pela inferior.  A principal
é a primeira janela do anel.  Com \\[universal-argument], pergunta qual frame."
  (interactive (list (gridwin--read-frame current-prefix-arg)))
  (gridwin--relayout frame 'master))

;;;###autoload
(defun gridwin-toggle-layout (&optional frame)
  "Alterna FRAME entre o layout mestre e a grade balanceada."
  (interactive (list (gridwin--read-frame current-prefix-arg)))
  (let ((frame (window-normalize-frame frame)))
    (gridwin--relayout frame
                       (if (eq (frame-parameter frame 'gridwin-layout) 'master)
                           gridwin-balanced-layout
                         'master))))

;;;###autoload
(defun gridwin-cycle (&optional n)
  "Gira os buffers pelo anel: o próximo vai para a janela principal.
O buffer que estava na principal vai para a última posição do anel.
A janela principal fica selecionada.  Com N, gira N posições;
N negativo gira no sentido contrário."
  (interactive "p")
  (let* ((ring (gridwin--ring (selected-frame)))
         (len (length ring)))
    (when (> len 1)
      (let ((states (mapcar #'gridwin--capture ring))
            (k (mod (or n 1) len)))
        (cl-loop for window in ring
                 for i from 0
                 do (gridwin--apply (nth (mod (+ i k) len) states) window))))
    (select-window (car ring))))

;;;###autoload
(defun gridwin-cycle-backward (&optional n)
  "Como `gridwin-cycle' com N, no sentido contrário.
O último buffer do anel vai para a janela principal."
  (interactive "p")
  (gridwin-cycle (- (or n 1))))

;;;###autoload
(defun gridwin-promote ()
  "Troca o buffer da janela selecionada com o da janela principal.
Se a selecionada já é a principal, troca com a segunda do anel.
Depois, seleciona a principal."
  (interactive)
  (pcase-let ((`(,ring . ,pos) (gridwin--ring-or-error)))
    (when (cdr ring)
      (let* ((a (nth pos ring))
             (b (nth (if (= pos 0) 1 0) ring))
             (sa (gridwin--capture a))
             (sb (gridwin--capture b)))
        (gridwin--apply sb a)
        (gridwin--apply sa b)))
    (select-window (car ring))))

;;;###autoload
(defun gridwin-focus-next (&optional n)
  "Seleciona a janela N posições adiante no anel, sem mexer nos buffers."
  (interactive "p")
  (let* ((ring (gridwin--ring (selected-frame)))
         (pos (or (cl-position (selected-window) ring) 0)))
    (select-window (nth (mod (+ pos (or n 1)) (length ring)) ring))))

;;;###autoload
(defun gridwin-focus-previous (&optional n)
  "Seleciona a janela N posições para trás no anel."
  (interactive "p")
  (gridwin-focus-next (- (or n 1))))

;;;###autoload
(defun gridwin-master-grow (&optional n)
  "Aumenta a janela principal em N passos de `gridwin-master-step'.
Aplica o layout mestre se ele ainda não estiver ativo."
  (interactive "p")
  (let* ((frame (selected-frame))
         (old (gridwin--master-fraction frame))
         (new (min 0.9 (max 0.1 (+ old (* (or n 1) gridwin-master-step))))))
    (set-frame-parameter frame 'gridwin-master-fraction new)
    (condition-case err
        (gridwin--relayout frame 'master)
      (user-error
       (set-frame-parameter frame 'gridwin-master-fraction old)
       (signal (car err) (cdr err))))
    (message "Janela principal: %d%%" (round (* 100 new)))))

;;;###autoload
(defun gridwin-master-shrink (&optional n)
  "Diminui a janela principal em N passos de `gridwin-master-step'."
  (interactive "p")
  (gridwin-master-grow (- (or n 1))))

;;;###autoload
(defun gridwin-new-window (&optional buffer)
  "Acrescenta uma janela logo depois da selecionada e refaz o layout.
A janela nova mostra BUFFER, ou interativamente `other-buffer', e fica
selecionada."
  (interactive)
  (let* ((frame (selected-frame))
         (ring (gridwin--ring frame))
         (pos (or (cl-position (selected-window) ring) (1- (length ring))))
         (states (mapcar #'gridwin--capture ring))
         (new (gridwin--state-make
               :buffer (or buffer (other-buffer (window-buffer) nil frame)))))
    (gridwin--layout frame
                     (append (cl-subseq states 0 (1+ pos))
                             (list new)
                             (nthcdr (1+ pos) states))
                     (gridwin--current-layout frame)
                     (1+ pos))))

;;;###autoload
(defun gridwin-delete-window ()
  "Remove a janela selecionada e refaz o layout com as que sobraram."
  (interactive)
  (pcase-let* ((`(,ring . ,pos) (gridwin--ring-or-error))
               (frame (selected-frame)))
    (unless (cdr ring)
      (user-error "gridwin: só resta uma janela"))
    (let ((states (mapcar #'gridwin--capture ring)))
      (gridwin--layout frame
                       (append (cl-subseq states 0 pos) (nthcdr (1+ pos) states))
                       (gridwin--current-layout frame)
                       (min pos (- (length ring) 2))))))

;;;; Teclas

(defvar gridwin-repeat-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "n") #'gridwin-cycle)
    (define-key map (kbd "p") #'gridwin-cycle-backward)
    (define-key map (kbd "j") #'gridwin-focus-next)
    (define-key map (kbd "k") #'gridwin-focus-previous)
    (define-key map (kbd "RET") #'gridwin-promote)
    (define-key map (kbd "l") #'gridwin-master-grow)
    (define-key map (kbd "h") #'gridwin-master-shrink)
    map)
  "Teclas que continuam valendo depois de um comando do gridwin.
Requer `repeat-mode'.")

(dolist (cmd '(gridwin-cycle gridwin-cycle-backward
               gridwin-focus-next gridwin-focus-previous
               gridwin-promote gridwin-master-grow gridwin-master-shrink))
  (put cmd 'repeat-map 'gridwin-repeat-map))

(defvar gridwin-command-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map gridwin-repeat-map)
    (define-key map (kbd "g") #'gridwin-arrange)
    (define-key map (kbd "m") #'gridwin-master)
    (define-key map (kbd "SPC") #'gridwin-toggle-layout)
    (define-key map (kbd "c") #'gridwin-new-window)
    (define-key map (kbd "x") #'gridwin-delete-window)
    map)
  "Mapa de prefixo do gridwin.  Ligue-o a uma tecla, por exemplo C-c w.")

(provide 'gridwin)
;;; gridwin.el ends here
