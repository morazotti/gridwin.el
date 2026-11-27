# gridwin.el

Janelas em grade balanceada e layout mestre para o Emacs, no estilo de um tiling window manager.

Em vez de empilhar N janelas estreitas lado a lado, o `gridwin` rearranja todas as janelas de um frame usando o espaço horizontal e o vertical.

## Layouts

| Layout   | Descrição |
|----------|-----------|
| `grid`   | Grade balanceada. Testa todas as combinações de linhas × colunas (com linhas/colunas de tamanhos diferentes quando N não fecha uma grade perfeita) e escolhe a que deixa as células mais próximas de `gridwin-aspect-ratio`. 8 janelas num monitor 16:9 viram 2 linhas × 4 colunas. |
| `bsp`    | Divisão binária recursiva: corta o retângulo ao meio no lado mais comprido, depois corta cada metade, e assim por diante. Cada parte recebe área proporcional ao número de janelas que vai conter. |
| `master` | Uma janela principal grande no canto superior esquerdo e as demais em "L" pela borda direita e pela borda inferior. |

As janelas formam um anel. No layout `master`, a ordem é: a principal, depois a coluna da direita de cima para baixo, depois a faixa de baixo da direita para a esquerda. `gridwin-cycle` gira os buffers por esse anel, de modo que o próximo buffer vai para a janela principal (como o `rotate` de um tiling WM).

As side windows (`display-buffer-in-side-window`) ficam onde estão; só a área principal do frame é rearranjada.

## Instalação

Requer Emacs 27.1 ou superior.

Clone o repositório e adicione-o ao `load-path`:

```elisp
(add-to-list 'load-path "~/repos/gridwin.el")
(require 'gridwin)
(keymap-global-set "C-c w" gridwin-command-map) ; Emacs 29+
;; ou: (global-set-key (kbd "C-c w") gridwin-command-map)
(repeat-mode 1) ; opcional: C-c w n n n ... para ciclar
```

## Comandos

| Comando                    | Ação |
|----------------------------|------|
| `gridwin-arrange`          | Grade balanceada (`C-u` pergunta o frame) |
| `gridwin-master`           | Layout mestre (`C-u` pergunta o frame) |
| `gridwin-toggle-layout`    | Alterna entre os dois |
| `gridwin-cycle`            | Próximo buffer vai para a janela principal |
| `gridwin-cycle-backward`   | Idem, no sentido contrário |
| `gridwin-promote`          | Joga a janela selecionada para a principal |
| `gridwin-focus-next`       | Move o foco pelo anel, sem mexer em buffers |
| `gridwin-focus-previous`   | Idem, no sentido contrário |
| `gridwin-master-grow`      | Aumenta a janela principal |
| `gridwin-master-shrink`    | Diminui a janela principal |
| `gridwin-new-window`       | Acrescenta uma janela e refaz o layout |
| `gridwin-delete-window`    | Remove a janela selecionada e refaz o layout |

## Teclas

`gridwin-command-map` é um mapa de prefixo (por exemplo, ligado a `C-c w`):

| Tecla | Comando |
|-------|---------|
| `g`   | `gridwin-arrange` |
| `m`   | `gridwin-master` |
| `SPC` | `gridwin-toggle-layout` |
| `c`   | `gridwin-new-window` |
| `x`   | `gridwin-delete-window` |
| `n` / `p` | `gridwin-cycle` / `gridwin-cycle-backward` |
| `j` / `k` | `gridwin-focus-next` / `gridwin-focus-previous` |
| `RET` | `gridwin-promote` |
| `l` / `h` | `gridwin-master-grow` / `gridwin-master-shrink` |

Com `repeat-mode`, as teclas `n p j k RET l h` (`gridwin-repeat-map`) continuam valendo após um comando, sem o prefixo.

## Customização

`M-x customize-group RET gridwin`

| Variável                      | Padrão | Descrição |
|-------------------------------|--------|-----------|
| `gridwin-aspect-ratio`        | `1.0`  | Proporção ideal (largura / altura) de cada janela, em unidades visuais. Valores maiores, como `1.6`, favorecem janelas mais largas. |
| `gridwin-uniformity-weight`   | `1.0`  | Peso dado a janelas de tamanhos parecidos. `0` considera só a proporção de cada janela; valores maiores preferem grades regulares. |
| `gridwin-balanced-layout`     | `grid` | Algoritmo usado por `gridwin-arrange`: `grid` ou `bsp`. |
| `gridwin-master-fraction`     | `0.6`  | Fração da largura e da altura do frame ocupada pela janela principal. |
| `gridwin-master-step`         | `0.05` | Quanto `gridwin-master-grow` e `gridwin-master-shrink` alteram a fração. |
| `gridwin-tty-char-ratio`      | `2.0`  | Altura / largura aproximada de uma célula de caractere em frames de terminal. |
