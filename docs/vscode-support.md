# Caron — Diagnóstico e Suporte ao Terminal Integrado do VS Code (Fase 4)

**Ambiente analisado:** VS Code `1.151.0` (`arm64`, Electron `43.8.13`, `--lang=pt-BR`), macOS 14+, Caron `0.4.0`.

---

## 1. Diagnóstico Real (O que funciona e o que não funciona)

### Inspeção do bundle real do VS Code (`1.151.0`)
Inspecionamos diretamente `/Applications/Visual Studio Code.app/Contents/Resources/app/node_modules.asar`, `out/vs/workbench/workbench.desktop.main.js`, `out/vs/workbench/contrib/terminal/common/scripts/shellIntegration-rc.zsh`, `Electron Framework` e o `~/Library/Application Support/Code/User/settings.json` local:

1. **Posicionamento no `@xterm/xterm` (descoberta principal da Fase 4):**
   - Na Fase 3, `CursorLocator.locateVSCodeTerminalCursor` ignorava o frame do próprio `AXFocusedUIElement` (`.xterm-helper-textarea`), subia até o primeiro ancestral com `width > 120 && height > 60` e estimava a linha/coluna usando DSR (`\e[6n`) + insets fixos (`topInset: 6, leftInset: 8`) + clamp de `cellHeight <= 32 pt` / `cellWidth <= 16 pt`.
   - Ao inspecionar o `@xterm/xterm` empacotado no VS Code 1.151.0 (`node_modules.asar`), confirmamos que o xterm.js executa `_syncTextArea()` em **todo `onCursorMove` e `onResize`**:
     ```js
     this.textarea.style.left   = (Math.min(this.buffer.x, this.cols - 1) * cell.width) + "px";
     this.textarea.style.top    = (this.buffer.y * cell.height) + "px";
     this.textarea.style.width  = (cell.width * charWidth) + "px";
     this.textarea.style.height = cell.height + "px";
     ```
   - Isso significa que o próprio elemento focado (`textarea.xterm-helper-textarea`) é posicionado na **célula exata do cursor** (já compensando splits, painel embaixo/lateral/aba do editor, zoom `⌘+`/`⌘−`, `terminal.integrated.fontSize`, `lineHeight`, scroll do viewport, sidebar aberta/fechada e DPI/monitor).
   - **Melhoria implementada em `CursorLocator`:**
     1. **Caminho primário:** ler `AXPosition`/`AXSize` diretamente do `AXFocusedUIElement` quando for `.xterm-helper-textarea` com dimensões plausíveis de célula (`2–64 pt × 8–96 pt`) e contido dentro do viewport `.xterm-screen` (descartando o estado inicial CSS `left: -9999em`).
     2. **Fallback preciso (`.xterm-screen`):** quando o textarea ainda não sincronizou (ou está fora do viewport após scroll para cima), escolher especificamente o ancestral com classe DOM `"xterm-screen"` (que tem `padding: 0`, largura exata `cols * cellW` e altura `rows * cellH` — sem barra de abas/título) aplicando `topInset = 0, leftInset = 0` e teto de célula ampliado (`cellWidth ≤ 40 pt`, `cellHeight ≤ 80 pt` para suportar zoom `⌘+` e `fontSize` alto) junto com DSR (`cursorRow`, `cursorCol`).
     3. **Rejeição estrita de elementos não-terminal:** rejeita explicitamente foco em `monaco-editor`, `inputarea`, `quick-input`, `find-widget` e `monaco-inputbox` (evitando falsos positivos quando o usuário abre a barra de busca `⌘F` dentro do painel do terminal ou muda para o editor).

2. **Limitação honesta do ambiente de testes automatizados:**
   - O processo de shell usado pelos testes automatizados não possui permissão de Acessibilidade (`AXIsProcessTrusted() == false`), e não há monitor externo conectado nesta máquina. Por isso, a lógica de resolução da árvore AX, fallback `.xterm-screen`, rejeição do editor/busca/paleta e matemática de zoom/splits foi coberta por testes unitários dedicados (`VSCodeCursorLocatorTests`), enquanto a conferência visual ao vivo dos 11 layouts de janela do VS Code precisa de validação interativa usando o `Caron.app` confiável (veja o roteiro na Seção 6).

---

## 2. Análise dos 11 Cenários de Precisão

| Cenário | Como o `CursorLocator` (Fase 4) trata | Status esperado | Observação |
| :--- | :--- | :--- | :--- |
| Painel embaixo | `.xterm-helper-textarea` direto; fallback `.xterm-screen` (inset `0, 0`) | Preciso (≤ 1 linha) | Ancoragem flipa acima do cursor se próximo à borda inferior/Dock |
| Painel na lateral (esquerda/direita) | Mesmo caminho: `.xterm-screen` reflete o retângulo real do painel lateral | Preciso (≤ 1 linha) | Independente da posição do painel |
| Terminal como aba do editor | `.xterm-screen` está dentro de `.editor-instance`, não de `.part.panel` | Preciso (≤ 1 linha) | Não depende de heurística de offset de painel |
| Painel maximizado | `.xterm-helper-textarea` e `.xterm-screen` acompanham redimensionamento (`onResize`) | Preciso (≤ 1 linha) | `kAXResizedNotification` oculta popup durante resize |
| Terminais divididos (split) | Cada split tem seu próprio `.xterm-screen` e `.xterm-helper-textarea` focado | Preciso (≤ 1 linha) | Corrige desalinhamento da Fase 3 em splits secundários |
| Vários terminais abertos | `AXFocusedUIElement` aponta apenas para o terminal ativo; troca de aba altera foco AX | Preciso | `kAXFocusedUIElementChangedNotification` fecha popup ao trocar de aba |
| Zoom da janela (`⌘+` / `⌘−`) | Chromium escala CSS px para DIPs no AX; clamp do fallback ampliado para `40×80 pt` | Preciso (≤ 1 linha) | Fase 3 travava em `16×32 pt` e desalinhava em zoom alto |
| `terminal.integrated.fontSize` / `lineHeight` diferentes | `_syncTextArea()` usa `dimensions.css.cell.{width,height}` reais; fallback divide `.xterm-screen` por `cols`/`lines` | Preciso (≤ 1 linha) | Sem dependência de métricas fixas |
| Scroll / scrollback | `buffer.y` é relativo ao viewport; se o usuário rolar para cima (`!isCursorInViewport`), fallback usa `.xterm-screen` + DSR | Preciso após digitar | Ao digitar, xterm.js volta automaticamente ao cursor e chama `_syncTextArea()` |
| Sidebar aberta / fechada | `.xterm-screen` e `.xterm-helper-textarea` reportam coordenadas absolutas de tela | Preciso | Independente da largura da sidebar |
| Retina e monitor externo | `convertAXRectToAppKit` usa a altura do display primário (`origin == .zero`) e `computePanelOrigin` escolhe o `NSScreen` que contém o cursor | Preciso em Retina; **pendente validação física em monitor externo** | Requer teste visual se houver monitor externo com escala diferente |

---

## 3. Conflitos com o Próprio VS Code

### 3.1 Sugestões nativas do VS Code (`terminal.integrated.suggest.enabled`) — **Conflito real**
- Verificado em `workbench.desktop.main.js`: no VS Code `1.151.0`, **`"terminal.integrated.suggest.enabled"` tem padrão `true`**.
- Verificado no `settings.json` do usuário: a chave não estava definida, logo o autocomplete nativo do terminal do VS Code está **ligado por padrão** e abre junto com o Caron (duas caixas disputando `Tab`, `Enter`, `↑`, `↓` e `Esc`).
- **Solução implementada no Caron:**
  - Novo `VSCodeConfigInspector` (100% local, leitura apenas de `~/Library/Application Support/Code/User/settings.json` com suporte a comentários JSONC e vírgulas finais).
  - Na aba **Preferences → Terminals**, quando o VS Code está habilitado (ou instalado), o Caron detecta se `"terminal.integrated.suggest.enabled": false` está ausente e exibe um alerta claro com botão para copiar o trecho pronto:
    ```json
    {
      "terminal.integrated.suggest.enabled": false,
      "editor.accessibilitySupport": "off"
    }
    ```

### 3.2 Shell Integration do VS Code (`VSCODE_INJECTION` / `shellIntegration-rc.zsh`) — **Compatível**
- Lemos integralmente `shellIntegration-rc.zsh` (341 linhas): ele registra apenas `add-zsh-hook precmd __vsc_precmd` e `add-zsh-hook preexec __vsc_preexec` para emitir sequências `OSC 633` (decorações de comando, sticky scroll e CWD).
- Ele **não** modifica widgets ZLE, `bindkey` nem `KEYTIMEOUT`. Portanto, o usuário **não** precisa desativar `terminal.integrated.shellIntegration.enabled` — basta desativar `terminal.integrated.suggest.enabled`.

### 3.3 Teclas (`Tab`, `Enter`, `↑`, `↓`, `Esc`) e `commandsToSkipShell`
Inspecionamos a lista padrão `DEFAULT_COMMANDS_TO_SKIP_SHELL` (`fZt`) no VS Code `1.151.0`:
- **`Tab`, `Enter`, `↑`, `↓`:** chegam normalmente ao shell **desde que** `terminal.integrated.suggest.enabled` seja `false`. Com ele ligado, o widget nativo do VS Code captura essas teclas quando `terminalSuggestWidgetVisible` está ativo.
- **`Esc`:** chega ao shell na situação normal de digitação, **exceto** quando um destes contextos do VS Code estiver ativo (todos na lista padrão de `commandsToSkipShell`):
  - `workbench.action.terminal.clearSelection` (há texto selecionado no terminal — o 1º `Esc` limpa a seleção e o 2º fecha o Caron);
  - `workbench.action.terminal.hideFind` (barra de busca `⌘F` aberta no terminal);
  - `notifications.hideToasts` (notificação toast visível no canto inferior direito do VS Code);
  - `workbench.action.closeQuickOpen` (paleta de comandos aberta).
  - Se o usuário quiser que `Esc` nunca seja capturado por toasts enquanto o terminal está focado, pode adicionar `"-notifications.hideToasts"` em `terminal.integrated.commandsToSkipShell` (não é necessário ativar `terminal.integrated.sendKeybindingsToShell: true`, que quebraria atalhos como `⌘P` e `⌘K`).

### 3.4 Troca de foco (Editor, Sidebar, Paleta de Comandos, Troca de Aba de Terminal)
- `TerminalFocusMonitor` observa `kAXFocusedUIElementChangedNotification` no processo do VS Code (além de `kAXMovedNotification`, `kAXResizedNotification`, `kAXFocusedWindowChangedNotification`, `didActivateApplicationNotification` e `didDeactivateApplicationNotification`).
- Qualquer mudança de foco para o editor, sidebar, paleta de comandos (`⌘⇧P`), busca (`⌘F`) ou troca de aba de terminal dispara `onShouldHide` imediatamente e fecha a caixa flutuante.

---

## 4. Desempenho e Mitigação do `AXManualAccessibility`

- **Causa raiz (Electron 43 / Chromium):** o atributo `AXManualAccessibility` existe apenas no nível do `NSApplication` (`AtomApplication`), não por subárvore DOM. Mantê-lo em `true` o tempo todo faz o Chromium manter a árvore AX ativa também para o editor Monaco (arquivos grandes, scroll, digitação).
- **Observação local:** no processo VS Code em execução (`PID 85382` + `Code Helper (Renderer) PID 85389`), o renderer consome ~303 MB de RSS com o Caron ativo (`58 MB` RSS no `CaronApp`), e o usuário já usa `"editor.accessibilitySupport": "off"` para evitar que o Monaco entre em *Screen Reader Optimized Mode*.
- **Otimização implementada na Fase 4 — Ativação sob demanda com desligamento automático fora do terminal:**
  1. Caron **não** ativa `AXManualAccessibility` quando o VS Code abre ou quando o usuário está apenas editando código — apenas quando uma atualização de buffer (`bufferUpdate`) realmente chega de uma sessão de terminal no VS Code.
  2. Quando o foco sai do terminal para o editor/sidebar/paleta (via `kAXFocusedUIElementChangedNotification`) ou quando o VS Code perde o foco do sistema (`didDeactivateApplicationNotification`), Caron verifica `NSWorkspace.shared.isVoiceOverEnabled`: se o VoiceOver não estiver ligado, define **`AXManualAccessibility = false`** no processo do VS Code, devolvendo o Chromium ao modo dormente enquanto o usuário abre e edita arquivos grandes no editor.
  3. Entre comandos consecutivos *dentro* do terminal, `AXManualAccessibility` permanece `true` para evitar custo de reconstrução a cada comando.

---

## 5. Decisão: Manter `Experimental` (opt-in) na v0.4.0

Apesar dos avanços substanciais acima (leitura direta de `.xterm-helper-textarea`, fallback `.xterm-screen` sem inset, desligamento dinâmico de `AXManualAccessibility` fora do terminal e detecção de conflito em `settings.json`), **mantemos o VS Code classificado como `Experimental` (desligado por padrão) na v0.4.0** por dois motivos objetivos ligados aos critérios de aceite:

1. **Conflito padrão fora da caixa no VS Code 1.151.0:** `"terminal.integrated.suggest.enabled"` vem `true` por padrão no VS Code. Habilitar o Caron por padrão no VS Code causaria **duas caixas de autocomplete sobrepostas** para qualquer usuário que ainda não ajustou seu `settings.json`.
2. **Validação visual pendente em todos os 11 layouts + monitor externo:** o ambiente automatizado não tem `AXIsProcessTrusted()` nem monitor externo conectado para atestar visualmente erro ≤ 1 linha em todos os 11 cenários ao vivo e medir a latência subjetiva de abertura de arquivos grandes no editor com `AXManualAccessibility` dinâmico.

Assim que você validar o roteiro abaixo no seu VS Code real (e decidirmos se um guia de configuração no onboarding cobre o `terminal.integrated.suggest.enabled: false`), promover para **Suportado (ligado por padrão)** será uma mudança de 1 linha em `CursorLocator.defaultSupportedTerminals`.

---

## 6. Roteiro de Teste Manual Específico para o VS Code

1. **Configurar o VS Code (evitar caixa dupla e modo screen reader):**
   Adicione ao `~/.config` / `~/Library/Application Support/Code/User/settings.json`:
   ```json
   {
     "terminal.integrated.suggest.enabled": false,
     "editor.accessibilitySupport": "off"
   }
   ```
2. **Habilitar no Caron:**
   Abra **Caron → Preferences… → Terminals**, confirme que o aviso de `terminal.integrated.suggest.enabled` some após o passo 1 e ative **Visual Studio Code (Integrated Terminal)**.
3. **Testar os 11 cenários de posição** (digite `git ` e `cd ` em cada um e confira erro ≤ 1 linha):
   - [ ] Painel do terminal embaixo (padrão)
   - [ ] Painel do terminal na lateral direita/esquerda
   - [ ] Terminal movido para a área de editores (*Move Terminal into Editor Area*)
   - [ ] Painel maximizado (`⌃⌘↑` / botão `^`)
   - [ ] Terminais divididos (split esquerdo e split direito — confirme que a caixa acompanha o split focado)
   - [ ] Vários terminais abertos (trocar de aba de terminal fecha o popup imediatamente)
   - [ ] Zoom da janela (`⌘+` 3× e `⌘−` 3×)
   - [ ] Alterar `"terminal.integrated.fontSize"` (ex.: `11` e `20`)
   - [ ] Terminal cheio após vários `ls -la` (scroll no fundo e após rolar para cima e voltar a digitar)
   - [ ] Sidebar aberta e fechada (`⌘B`)
   - [ ] Tela Retina interna e monitor externo (se disponível)
4. **Testar conflitos e troca de foco:**
   - [ ] Confirme que apenas a caixa do Caron aparece (sem o popup nativo do VS Code)
   - [ ] `Tab`, `Enter` (com e sem destaque), `↑`/`↓` e `Esc` funcionam identicamente ao Terminal.app
   - [ ] Com o popup aberto, clique no editor de código, na sidebar, pressione `⌘⇧P` (paleta) e `⌘F` (busca no terminal): a caixa deve sumir imediatamente em todos os casos
5. **Testar desempenho no editor:**
   - [ ] Saia do terminal para um arquivo grande no editor (ex.: > 5.000 linhas), role e digite rapidamente — observe no Monitor de Atividade se o uso de CPU do `Code Helper (Renderer)` permanece igual ao de quando o Caron está fechado.
