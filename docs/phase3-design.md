# Caron — Fase 3: Design Técnico (Bash, Fish, Terminais e Desempenho)

Este documento resume a investigação técnica da Etapa 1 (com todos os ajustes aprovados antes da implementação da Etapa 2). Todas as regras aprovadas nas Fases 1 e 2 (regra do `Enter`, `Esc` instantâneo com restauração do valor do usuário, JSON compacto no IPC, 100% local sem telemetria e zero travamento quando o app está fechado) permanecem inalteradas.

---

## 1. Integração com Bash

### Versão mínima suportada e modo `vi`
- **Mínimo suportado:** **Bash ≥ 4.3** (recomendado **Bash 5.x** via Homebrew: `brew install bash`, testado localmente com Bash 5.3.20).
- **Por que o `/bin/bash` padrão do macOS (3.2.57) não é suportado:** verificado localmente em `/bin/bash`:
  - `READLINE_LINE` e `READLINE_POINT` não existem (introduzidos no Bash 4.0).
  - FDs dinâmicos (`exec {fd}<>...`) e `coproc` não existem (Bash 4.0/4.1).
  - `keyseq-timeout` do Readline não existe (Readline 6.3 / Bash 4.3).
- Se `init.bash` for carregado no Bash < 4.3, ele sai silenciosamente sem erro (`return 0`). O `caron install --shell bash` detecta a versão instalada e avisa claramente caso só exista o `/bin/bash` 3.2.
- **Modo `vi` (`set -o vi`):** detectado via `[[ -o vi ]]` e `bind -V` (`editing-mode` = `vi`). No modo `vi` do Bash, `Esc` troca para `vi-command` e muitas teclas imprimíveis são comandos modais; por segurança, o Caron se desativa automaticamente quando `vi` está ativo (com aviso documentado) para nunca interferir em fluxos modais.

### Transporte persistente sem `fork` por tecla e sem conflitar com `coproc`
- **Por que NÃO ocupar o slot `coproc`:** o Bash suporta apenas um `coproc` ativo por shell; abrir um `coproc` próprio quebraria scripts/usuários que já têm um `coproc` rodando.
- **Transporte via FIFOs privados + FDs dinâmicos (`caron bridge`):**
  - `init.bash` cria um par de FIFOs em diretório privado `0700` no `$TMPDIR`, inicia `caron bridge` via subshell desacoplado `( exec caron bridge ... & )` (não ocupa `coproc`, não entra na tabela `jobs`, não emite `[1]+ Done`) e abre dois FDs dinâmicos (`exec {wfd}<>"$in" {rfd}<>"$out"`).
  - `caron bridge` usa socket Unix não-bloqueante com timeout rígido (`poll()` ≤ 30–50 ms), limpa os arquivos FIFO ao abrir e encerra automaticamente ao receber `EOF` quando o Bash fechar (mesmo em `SIGKILL`).
  - Se `mkfifo` falhar ou não puder iniciar o bridge, cai para `caron ipc` com timeout rígido (ou desativa com aviso em `stderr` se o helper não existir).
  - Antes de conectar, testa `[[ -S "$sock" ]]` (builtin sem `fork`, com *backoff* de 2 s): com o app fechado, nenhum processo é criado (< 0,05 ms).

### Leitura/edição da linha, `~/.inputrc`, plugins e bracketed paste
- **Preservação de `~/.inputrc` e plugins:** antes de registrar qualquer tecla, `init.bash` inspeciona `bind -p`, `bind -s` e `bind -X`:
  - **Teclas imprimíveis (`0x20`–`0x7E`):** só substitui teclas que estejam atualmente ligadas a `self-insert`. Qualquer tecla já personalizada pelo usuário (ex.: `" ": magic-space` no `~/.inputrc` ou atalhos de plugins) é preservada intacta.
  - **Teclas de controle (`Tab`, `Enter`, `↑`, `↓`, `Esc`):** captura os bindings originais (função Readline, macro ou `bind -x`) em `_CARON_ORIG_*` (preservados entre auto-reloads) e delega a eles sempre que o menu estiver fechado ou quando o fallback for solicitado.
  - **Bytes ≥ `0x80` (UTF-8 / IME / acentos / emojis):** nunca interceptados, preservando composição nativa do macOS; o buffer UTF-8 completo é sincronizado na próxima tecla ASCII/controle.
- **Bracketed paste:** o Readline 8.1+ (Bash 5.1+) trata `\e[200~`…`\e[201~` nativamente em C (`bracketed-paste-begin`) inserindo o texto inteiro de uma vez **sem** disparar `bind -x` por caractere; garantimos `enable-bracketed-paste on` quando disponível e testamos colagem multi-caractere em PTY para confirmar zero enxurrada de chamadas IPC por caractere.
- **Substituto do `zle -F` (consulta síncrona curta nas teclas de controle):**
  - `Tab`, `Enter`, `↑`, `↓` e `Esc` usam macros de 2 passos do Readline (`\C-x\C-a` prepara/consulta sincronamente via `read -r -t 0.05` com `expectReply: true`, reatribuindo `\C-x\C-b` dinamicamente para o fallback original, `accept-line`, ou no-op).
  - Envia o `READLINE_LINE`/`READLINE_POINT` atual no `keyAction` caso o buffer tenha mudado via paste ou UTF-8 antes da tecla de controle.
  - Mantém exatamente a mesma regra do `Enter` / pré-seleção do Zsh (`acceptLine: true` quando há destaque; `accept-line` direto quando não há destaque).

### Hooks não-destrutivos (`bash-preexec`, `starship`, `atuin`, `iTerm2`) e `Esc` instantâneo
- **Ordem de integração de hooks (nunca sobrescreve hooks existentes):**
  1. Se **`ble.sh`** estiver ativo (`BLE_VERSION` / `_ble_version`): detecta e evita sobrescrever bindings (documentado).
  2. Se **`bash-preexec`** estiver carregado (`bash_preexec_imported` / `__bp_imported` / `precmd_functions` + `preexec_functions`): acrescenta `_caron_precmd` a `precmd_functions` e `_caron_preexec` a `preexec_functions` (idempotente), sem tocar em `PROMPT_COMMAND` nem em `trap DEBUG`.
  3. **Caso contrário (Bash puro, Starship sem bash-preexec, iTerm2 shell integration, etc.):**
     - **`PROMPT_COMMAND`:** verifica `declare -p PROMPT_COMMAND` — se for array (`declare -a`, Bash 5.1+), faz `PROMPT_COMMAND+=(_caron_precmd)`; se for string, concatena com `\n` sem remover nem duplicar comandos existentes; preserva `$?` na entrada e saída de `_caron_precmd` para não quebrar indicadores de status como o Starship.
     - **`trap DEBUG`:** inspeciona `trap -p DEBUG`, salva o comando existente (sem encadear duas vezes no auto-reload), preserva `$?` e `$_` e executa o trap original junto com `_caron_preexec` (usando guarda `_CARON_IN_PROMPT=1` para executar o preexec uma única vez por linha de comando, sem disparar em estágios internos de pipeline nem dentro do `PROMPT_COMMAND`).
- **`Esc` instantâneo (`keyseq-timeout`):** captura o valor original via `bind -V` (`_CARON_USER_KEYSEQ_TIMEOUT`), ajusta `bind 'set keyseq-timeout 10'` no precmd e restaura o valor original do usuário no preexec.
- **Auto-reload:** `precmd` verifica `mtime` de `init.bash` e recarrega preservando `_CARON_ORIG_*`, o trap original salvo e o `keyseq-timeout` original do usuário.
- **Validação em PTY:** testado com **Starship 1.28.0** e **bash-preexec 0.7.0** reais instalados no PTY.

### Limitações honestas do Bash
1. **Exige Bash ≥ 4.3** (usuários precisam instalar `brew install bash`; `/bin/bash` 3.2 do macOS não é suportado).
2. **Modo `vi` (`set -o vi`):** Caron desativa automaticamente no modo `vi` do Bash para não quebrar `Esc` / bindings modais.
3. **Caracteres multibyte (acentos/emojis) e paste:** não disparam `bufferUpdate` no meio do caractere/paste; sincronizam na tecla ASCII/controle seguinte (espaço, `/`, Backspace, `Tab`, etc.).
4. **Clique com o mouse no overlay:** sem leitor assíncrono no Readline ocioso, seleção no Bash é via teclado (`↑`/`↓`/`Tab`/`Enter`/`Esc`).
5. **`ble.sh`:** desativado automaticamente quando `ble.sh` é detectado.

---

## 2. Integração com Fish

### Versão mínima e compatibilidade 3.6 + 4.x
- **Mínimo suportado:** **Fish ≥ 3.6** e **Fish 4.x** (testado localmente em PTY com Homebrew **Fish 4.9.3**).
- **Mudança de sintaxe do `bind` entre Fish 3.6 e 4.x:**
  - Fish 4.0 substituiu nomes de teclas (`tab`, `enter`, `escape`, `ctrl-g`, `up`, `down`, `left`, `right`, `backspace`, `delete`) e depreciou `-k` (`-k up`, `-k down`, `-k dc`, etc.).
  - `init.fish` detecta a versão major de `$FISH_VERSION` (≥ 4 vs 3.x) e usa automaticamente a tabela de teclas correta para registrar bindings **e** para capturar/restaurar bindings personalizados do usuário (`bind --user` / `bind --preset` + `bind --list-functions` para diferenciar funções nativas `commandline -f ...` de funções/comandos arbitrários do usuário).
  - Como o Homebrew oferece apenas o Fish 4.9.3, os testes reais em PTY cobrem Fish 4.9.3 de ponta a ponta e testes unitários dedicados validam o branch Fish 3.6 (geração de comandos `bind`, parsing de saídas de `bind` 3.6 e delegação de bindings preservados).

### Hooks, captura por tecla e `Esc` instantâneo
- **Leitura/edição:** `commandline -b`, `commandline -C`, `commandline -r`, `commandline -f execute`, `commandline -f complete`, `commandline -f up-or-search`, `commandline -f down-or-search`.
- **Captura por tecla:** `bind '' self-insert _caron_on_keystroke` (no modo `default` e em `-M insert` se aplicável), mantendo UTF-8/IME/paste nativos do Fish, mais Backspace, Delete e `←`/`→`.
- **Ciclo de vida e `Esc` instantâneo:**
  - `--on-event fish_prompt`: verifica `mtime` de `init.fish` para **auto-reload** (preservando `_caron_orig_*` e o delay original), aplica `fish_escape_delay_ms` (padrão 10 ms, configurável via `CARON_ESCAPE_DELAY_MS`) e envia `promptReady`.
  - `--on-event fish_preexec`: fecha menu, restaura `fish_escape_delay_ms` do usuário e envia `commandStart`.
  - `--on-event fish_exit`: envia `goodbye`.

### Helper Swift `caron ipc` com timeout rígido (medição real)
Medido empiricamente em Apple Silicon (20 execuções após 2 aquecimentos):

| Comando | min | p50 | p95 | max |
| :--- | ---: | ---: | ---: | ---: |
| `/usr/bin/true` (piso do kernel) | 1,18 ms | 1,36 ms | 1,55 ms | 2,12 ms |
| `caron --help` (binário Swift CLI atual) | 2,96 ms | **3,24 ms** | **3,93 ms** | 4,07 ms |

- **Garantia anti-travamento:** `caron ipc` usa socket não-bloqueante (`O_NONBLOCK`) com deadline absoluto (`poll()` em `connect`, `write` e `read`, padrão `--timeout-ms 30` para `--send-only` e `--timeout-ms 50` para `--wait`). Mesmo que o `Caron.app` congele mantendo o socket aceito, `caron ipc` encerra dentro do limite e o Fish nunca trava.
- **App fechado:** antes de invocar `caron ipc`, o Fish testa `test -S "$sock"` (builtin sem `fork`, < 0,05 ms) com *backoff* de 2 s — zero spawn com o app fechado.
- **Sessões efêmeras (`ephemeral: true`):** como cada chamada abre/fecha o socket, o `AppCoordinator` mantém o estado da sessão aberto até `dismiss`, `commandStart`, `promptReady`, `goodbye`, buffer vazio ou perda de foco.
- **Escaping próprio do Fish (`ShellKind.fish`):**
  - Aspas simples `'...'`: `\'` e `\\` (diferente de POSIX `'\''`).
  - Aspas duplas `"..."`: apenas `\"`, `\\` e `\$` (`` ` `` e `!` são literais).
  - Fora de aspas: escapa espaço e metacaracteres do Fish (`' " \ $ & ; ( ) * ? ~ # [ ] < > | { } % , ^`), preservando `~/` inicial quando solicitado e Unicode intacto.

### Limitações honestas do Fish
1. **~3–4 ms por tecla** devido ao spawn one-shot de `caron ipc` (abaixo da percepção humana, maior que `zsocket` do Zsh).
2. **Clique com o mouse no overlay:** não injeta no prompt ocioso do Fish (navegação via teclado).
3. **Autosuggestions nativas do Fish:** continuam funcionando em paralelo sem conflito.

---

## 3. DSR (`\e[6n`) Seguro Contra Perda de Typeahead

- **Escopo estrito:** DSR (`\e[6n`) **NUNCA** é enviado no Terminal.app nem no iTerm2 (que possuem `AXBoundsForRange` preciso). Só é ativado quando o terminal detectado é um dos terminais experimentais que precisam de posição geométrica (Ghostty via `GHOSTTY_RESOURCES_DIR`/`TERM_PROGRAM=ghostty`, WezTerm via `WEZTERM_PANE`/`TERM_PROGRAM=WezTerm`, VS Code via `TERM_PROGRAM=vscode`/`VSCODE_INJECTION`).
- **Proteção completa de typeahead (sem depender de `TIOCSTI`, confirmado como `EACCES` no macOS):**
  1. **Não envia `\e[6n` durante o prompt/typeahead inicial:** o DSR é consultado de forma preguiçosa dentro do editor de linha (no primeiro envio ocioso de `bufferUpdate` do prompt, no máximo 1 vez por prompt, com cache do ponto-âncora `(promptRow, promptCol)`).
  2. **Checagem `poll(tty_fd, POLLIN, 0)` antes de escrever `\e[6n`:** se já houver qualquer byte digitado pelo usuário aguardando na fila do TTY (ex.: digitação imediata após o prompt), a consulta DSR é **pulada completamente** — nenhum `\e[6n` é enviado e nenhuma tecla é tocada.
  3. **Separação de typeahead em voo + timeout curto (~35 ms):** quando `poll(0) == 0`, o leitor coloca `/dev/tty` temporariamente em modo raw sem eco (`-ICANON -ECHO`), envia `\e[6n` e lê com deadline rígido de 35 ms. Qualquer byte que chegue *antes* da resposta `\e[<row>;<col>R` (ou antes do timeout) é preservado em `typeahead` — nunca descartado e nunca exibido como `^[[n;nR` — e reinjetado no editor de linha do shell (`zle -U` no Zsh, `READLINE_LINE`/`READLINE_POINT` no Bash, `commandline -i` no Fish). Se o terminal não responder dentro de 35 ms, desiste silenciosamente pelo resto daquele prompt.
- **Teste dedicado em PTY:** digitação imediata logo após o prompt (e durante resposta DSR) verificando 0 teclas perdidas e 0 lixo `^[[n;nR` na saída.

---

## 4. Extensão Retrocompatível do Protocolo IPC (v1)

Mantém 100% de compatibilidade com o `init.zsh` existente (JSON compacto sem espaços, nenhum campo obrigatório novo):
- `KeyActionMessage`: adiciona `expectReply: Bool?`, `buffer: String?`, `cursor: Int?`, `cwd: String?`, `ephemeral: Bool?` (todos omitidos pelo Zsh). Quando `expectReply: true`, o servidor sempre responde `apply` ou `noop` (`fallback: "historyUp" | "historyDown" | "completeWord" | "acceptLine" | "none"`), permitindo consulta síncrona curta no Bash e Fish.
- `HelloMessage` / `BufferUpdateMessage` / `PromptReadyMessage` / `CommandStartMessage`: adiciona `ephemeral: Bool?` (para sessões one-shot do Fish) e `weztermPaneId: String?` (no `hello` / `promptReady`, a partir de `$WEZTERM_PANE`).
- `BufferUpdateMessage`: mantém `cursorRow` / `cursorCol`, preenchidos via DSR seguro apenas nos terminais experimentais.

---

## 5. Classificação dos Terminais (Ghostty, WezTerm e VS Code)

| Terminal | Bundle ID | `AXBoundsForRange` | Estratégia adotada | Padrão | Classificação |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Terminal.app** | `com.apple.Terminal` | Sim (preciso) | AX exato + fallback geométrico (sem DSR) | Ligado | **Suportado** |
| **iTerm2** | `com.googlecode.iterm2` | Sim (preciso) | AX exato + fallback geométrico (sem DSR) | Ligado | **Suportado** |
| **Ghostty** | `com.mitchellh.ghostty` | **Não** (Issue #9932: atributo ausente; consultar `AXVisibleCharacterRange` trava até 3 s em scrollbacks grandes) | Pula `AXBoundsForRange` / `AXVisibleCharacterRange`; usa frame da superfície focada (`AXFocusedUIElement`) + `(cursorRow, cursorCol)` via DSR seguro | Desligado (ativável em Preferências) | **Experimental** |
| **WezTerm** | `com.github.wez.wezterm` | **Não** (renderização GPU) | `wezterm cli list --format json` filtrado por `$WEZTERM_PANE` **no máximo 1 vez por prompt (com cache por sessão/prompt, timeout ≤ 30 ms)** + ajuste em memória por coluna digitada + frame AX; fallback DSR | Desligado (ativável em Preferências) | **Experimental** |
| **VS Code (terminal integrado)** | `com.microsoft.VSCode` | **Não** (Electron / xterm.js) | Ativa `AXManualAccessibility` somente se o usuário habilitar; verifica se o elemento focado está no terminal integrado (não no editor) + frame do container + DSR seguro | **Desligado por padrão** (com aviso de performance) | **Experimental** *(opt-in)* |

### Detalhes importantes
- **WezTerm com cache por prompt:** `wezterm cli` **nunca** é chamado a cada tecla — apenas uma vez por prompt (invalidado em `promptReady`/`commandStart`/mudança de janela), com timeout rígido de 30 ms; durante a digitação dentro do mesmo prompt, a coluna do cursor é atualizada em memória pelo delta de posição no buffer. Limitação: `wezterm cli list` não informa o offset `(x, y)` de splits secundários.
- **VS Code desligado por padrão com aviso explícito:** na aba *Terminals* das Preferências, o toggle do VS Code vem **desligado por padrão** e exibe um aviso claro de que ativá-lo habilita `AXManualAccessibility` (toda a árvore de acessibilidade do Electron), o que pode deixar o VS Code mais lento.

---

## 6. Plano de Benchmark e Desempenho (`caron-bench`)

- **Executável:** `swift run -c release caron-bench` (reproduzível, saída tabular):
  1. **Sugestões estáticas** (`git `, `git pu`, `docker `, `kubectl `, `ls -`, comando `cd`, `aws s3 ` — 200 iterações cada, p50/p95/p99). **Meta: p95 < 50 ms.**
  2. **Sugestões com generators** (`git push origin ` em repo Git, `npm run ` com `package.json`, `make ` com `Makefile`, frio e aquecido — 50 iterações). **Meta: p95 < 100 ms.**
  3. **Abertura & memória do `caron-specs.pack` (8,2 MB / 1.468 specs):** mede tempo de carga do `manifest.json` (116,7 KiB), abertura memory-mapped do pack, preload das 4 specs principais, carga de 50 specs variadas e RSS (`mach_task_basic_info`) antes e depois.
- Qualquer métrica acima do limite será otimizada na Etapa 2 antes do encerramento da fase.
