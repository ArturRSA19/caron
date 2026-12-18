# Caron — Referência Técnica

*[Read in English](TECHNICAL.md) · [Voltar ao README](../README.pt-BR.md)*

Este documento explica como o Caron funciona por dentro: detalhes de shells e terminais, compilação a partir do código-fonte, o comando `caron`, benchmarks, temas e arquitetura. Se você só quer instalar e usar o Caron, o [README](../README.pt-BR.md) é suficiente.

---

## Recursos

- **Assistente de Primeira Execução (5 passos):** Guia novos usuários sem precisar abrir o terminal para configurar — Acessibilidade (com detecção de permissão desatualizada após trocar de build), seleção e prévia de shells com backup (Zsh, Bash, Fish), Terminais e aviso somente-leitura do VS Code, teste ao vivo com `git `, opção **Abrir ao iniciar sessão** (`SMAppService`, desligada por padrão) e escolha explícita de atualizações automáticas (dois botões neutros, sem opção pré-selecionada). Pode ser reaberto a qualquer momento pelo menu (**Setup Assistant…**).
- **Scripts de shell sempre atualizados (com proteção contra edições):** Ao abrir, o Caron mantém `~/.config/caron/init.{zsh,bash,fish}` sincronizados com a versão do app (sem nunca alterar `~/.zshrc`/`~/.bashrc`/`config.fish`) e usa hash SHA-256 para nunca sobrescrever arquivos editados à mão sem perguntar.
- **Diagnóstico integrado (`caron doctor`):** Execute `caron doctor` (ou `caron doctor --json`, ou clique em **Copy Diagnostics** em **Preferences → General**) para um diagnóstico completo com `✓`/`✗`, dicas de correção e sem dados pessoais (troca o caminho da home por `~`) — incluindo versões, assinatura, Acessibilidade, ping no socket, shells, terminal ativo, conflito do VS Code e status de atualizações (**Updates**, sem nunca expor a chave pública nem URLs extras).
- **Visual nativo do macOS:** `NSPanel` `.floating` sem borda e não ativante (nunca rouba o foco do terminal) com blur nativo (`NSVisualEffectView`), cantos arredondados e troca automática entre modo claro e escuro do macOS com 4 temas originais em JSON (`Caron Mist`, `Caron Slate`, `Caron Ink`, `Caron Aurora`).
- **Janela de Preferências em SwiftUI (`⌘,`):** Editor ao vivo de cores, fonte, raio, largura, altura de linha, opacidade e blur com pré-visualização interativa do overlay real; duplicação/reset de temas JSON personalizados; atalhos e ajuste de `CARON_KEYTIMEOUT`; terminais habilitados; e ativar/desativar por comando nos 716 comandos disponíveis.
- **Integração Multi-Shell (Zsh, Bash ≥ 4.3, Fish 3.6+ / 4.x):**
  - **Zsh:** Módulos nativos `zsh/net/socket`, `zsh/system`, `zsh/zselect` e `zle -F -w` (zero `fork` por tecla), auto-reload no `precmd` preservando widgets do usuário e `Esc` instantâneo via `KEYTIMEOUT`.
  - **Bash (≥ 4.3 / 5.x via Homebrew):** Transporte persistente via FIFO (`caron bridge`, zero `fork` por tecla e sem ocupar o slot de `coproc`), macros de 2 passos no Readline, hooks não-destrutivos compatíveis com `bash-preexec`, `Starship`, `PROMPT_COMMAND` em array e `trap DEBUG` encadeado, preservação de `~/.inputrc` e bracketed paste, auto-reload e `Esc` instantâneo via `keyseq-timeout`.
  - **Fish (3.6+ e 4.x):** Hooks nativos `self-insert` + `expand-abbr`, helper `caron ipc` com timeout rígido (zero spawn com app fechado), escaping próprio do Fish, auto-reload preservando atalhos do usuário e `Esc` instantâneo via `fish_escape_delay_ms`.
- **Navegação previsível no teclado (idêntica no Zsh, Bash e Fish):**
  - Com o `BUFFER` vazio, o menu **nunca abre**, preservando `↑`/`↓` para navegar o histórico do shell.
  - `Tab` completa o item destacado (ou o primeiro item) sem executar a linha.
  - `Enter` completa o item destacado e deixa o shell executar a linha (`acceptLine`); a 1ª sugestão só vem pré-selecionada quando completa uma palavra parcial (`cd doc` → `cd Documents/`). Sem destaque (ex.: `cd ` ou `cd Documents/`), `Enter` executa exatamente o que foi digitado.
  - `Esc` fecha o menu na hora (~10 ms).
- **Biblioteca completa do `withfig/autocomplete` no JavaScriptCore:** Empacota 1.468 specs compiladas (716 comandos raiz + aliases e sub-specs dinâmicas via `loadSpec`/`createVersionedSpec` para `git`, `npm`, `docker`, `kubectl`, `brew`, `cargo`, `aws`, `az`, `gcloud`, `dotnet`, `make`, `cd`, `ls`, etc.) num arquivo memory-mapped de 8,2 MB (`caron-specs.pack`) com cache LRU limitado no JSC. Suporta generators `script` + `postProcess`/`splitOn`, `async custom`, `generateSpec` e `filepaths`/`keyValue`/`valueList` com bloqueio estrito de comandos de rede, timeout e cache invalidado por `mtime`/TTL.
- **Ordenação inteligente:** Subcomandos mais usados do `git` (`status`, `commit`, `push`, `pull`, `checkout`, `add`...) aparecem no topo em `git `; pastas e arquivos ficam em ordem alfabética (com pastas primeiro) quando nada foi digitado ainda; nomes de comando são filtrados apenas por prefixo; além de ranking por prefixo + fuzzy + frequência local.
- **Escaping por shell (`ShellEscaper`):** Escapa espaços, aspas, `$`, `` ` ``, `(`, `)`, `&`, `;`, `*`, `?`, `~` no meio de nomes e preserva Unicode (acentos, CJK, emojis) usando regras POSIX para Zsh/Bash e regras nativas do Fish (`\'`/`\\` em aspas simples e `` ` ``/`!` literais em aspas duplas).
- **Ícones e tags do Finder:** Usa `NSWorkspace.shared.icon(forFile:)` em resolução Retina (preservando ícones e cores personalizados das pastas no Finder com atualização automática por `mtime`), além de exibir as tags coloridas do Finder e SF Symbols para subcomandos, flags, branches, remotes e scripts.
- **Terminais suportados e experimentais:** `Terminal.app` e `iTerm2` (suportados via Accessibility API exata), além de suporte experimental opt-in para `Ghostty`, `WezTerm` e terminal integrado do `VS Code` (leitura ao vivo do `.xterm-helper-textarea`, `AXManualAccessibility` dinâmico e detecção de conflitos no `settings.json`).
- **Atualizações automáticas assinadas (Sparkle 2.11, EdDSA):** Desligadas por padrão até escolha explícita no Passo 5 do Assistente (ou aviso único na primeira abertura da `1.0.0` para usuários da `0.x`) ou em **Preferências → General → Updates (Optional)**. Verifica cada arquivo com a chave pública Ed25519 embutida (`packaging/sparkle/public-ed-key.txt` → `SUPublicEDKey`), atualiza no mesmo local preservando a permissão de Acessibilidade (mantendo o mesmo certificado de assinatura) e nunca envia telemetria ou perfil de sistema. O item **Check for Updates…** da barra de menus funciona sempre sob demanda. Veja [docs/distribution.md](distribution.md) e [docs/update-testing.md](update-testing.md).

---

## Privacidade

- **Local-First e Sem Telemetria:** Tudo roda localmente no seu Mac. Qualquer generator de spec que tente invocar comandos de rede (`curl`, `wget`, `ssh`, etc.) é bloqueado no `GeneratorRunner`.
- **Única Exceção de Rede (Opcional — Atualizações):** A verificação de atualizações do Sparkle vem **desligada por padrão** e é exibida claramente em **Preferências → General**. Quando ativada (ou acionada manualmente em **Check for Updates…**), busca apenas o `appcast.xml` assinado por EdDSA no GitHub Releases, sem enviar perfil de sistema, telemetria ou conteúdo de comandos.
- **Sem log de comandos:** O conteúdo do `BUFFER`, diretórios e argumentos nunca são gravados em log por padrão.
- **Socket privado:** Criado em `$TMPDIR` com permissão `0600`.

---

## Matriz de Compatibilidade

### Shells

| Shell | Status | Versão mínima | Transporte | Limitações conhecidas |
| :--- | :--- | :--- | :--- | :--- |
| **Zsh** | **Suportado** | Zsh 5.9+ (padrão do macOS) | `zsocket` + `zle -F -w` nativos (0 forks/tecla) | Conjunto completo, incluindo clique com mouse no overlay |
| **Bash** | **Suportado** | **Bash ≥ 4.3** (recomendado 5.x via `brew install bash`) | Bridge persistente via FIFO `caron bridge` (0 forks/tecla, sem usar `coproc`) | `/bin/bash` 3.2 do macOS não é suportado (sai silenciosamente); desativa automaticamente em `set -o vi` e `ble.sh`; multibyte/paste sincroniza na próxima tecla ASCII/controle; clique com mouse não injeta no Readline ocioso |
| **Fish** | **Suportado** | **Fish 3.6+ e 4.x** (`brew install fish`) | `caron ipc` com timeout rígido (~3–4 ms/tecla; 0 forks offline) | Clique com mouse não injeta no prompt ocioso; Fish 4.x validado em PTY real e branch Fish 3.6 validado por testes unitários dedicados |

### Terminais

| Terminal | Bundle ID | Status | Posicionamento | Padrão | Limitações conhecidas |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Terminal.app** | `com.apple.Terminal` | **Suportado** | `AXBoundsForRange` exato + fallback geométrico (nunca usa DSR) | Ligado | — |
| **iTerm2** | `com.googlecode.iterm2` | **Suportado** | `AXBoundsForRange` exato + fallback geométrico (nunca usa DSR) | Ligado | — |
| **Ghostty** | `com.mitchellh.ghostty` | **Experimental** | Frame da superfície focada (`AXFocusedUIElement`) + DSR seguro (`\e[6n`) | Desligado (ativável em Preferências → Terminals) | Pula `AXBoundsForRange`/`AXVisibleCharacterRange` para evitar travamento da Issue #9932 em scrollbacks grandes; prompts multilinha complexos podem deslocar levemente |
| **WezTerm** | `com.github.wez.wezterm` | **Experimental** | `wezterm cli list --format json` em cache 1× por prompt (timeout ≤ 30 ms) + delta em memória + fallback DSR | Desligado (ativável em Preferências → Terminals) | `wezterm cli list` não informa o offset `(x, y)` de splits secundários |
| **VS Code (Terminal Integrado)** | `com.microsoft.VSCode` | **Experimental (opt-in)** | Caret ao vivo `.xterm-helper-textarea` dentro de `.xterm-screen` + `AXManualAccessibility` dinâmico + fallback `.xterm-screen`/DSR | **Desligado por padrão** | O VS Code 1.151+ ativa sugestões próprias no terminal por padrão (recomenda-se `"terminal.integrated.suggest.enabled": false`; as Preferências detectam o conflito com cópia em 1 clique). O AX dinâmico desativa ao sair do terminal. Veja [docs/vscode-support.md](vscode-support.md). |

---

## Requisitos

- macOS 14.0 (Sonoma) ou superior (Apple Silicon e Intel)
- Swift 6.0+ / Xcode Command Line Tools
- Um dos shells suportados: Zsh 5.9+ (padrão do macOS), Bash ≥ 4.3 (`brew install bash`) ou Fish 3.6+ / 4.x (`brew install fish`)

---

## Instalação

### Opção 1: Homebrew Cask *(ainda não publicado — template do tap em [`packaging/homebrew/`](../packaging/homebrew/))*

```bash
brew tap ArturRSA19/caron
brew install --cask caron
caron install --shell zsh   # ou: bash | fish
```

Para desinstalar completamente:

```bash
caron uninstall
brew uninstall --cask --zap caron
```

### Opção 2: Script Instalador (`install.sh`, com verificação SHA-256)

Baixa a release do GitHub, valida estritamente o checksum SHA-256, instala em `/Applications/Caron.app` e executa `caron install` (mantendo backup, prévia e confirmação):

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
```

Para desinstalar tudo (app, `~/.config/caron`, preferências, caches e blocos nos arquivos dos shells com backup):

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash -s -- --uninstall
```

> **Aviso na primeira abertura (builds sem notarização):** Se a release foi gerada sem um certificado **Developer ID Application** notarizado pela Apple, o Gatekeeper exibirá um aviso na primeira abertura. Após conferir o SHA-256, clique com o **botão direito** em `/Applications/Caron.app` → **Abrir** (ou libere em **Ajustes do Sistema → Privacidade e Segurança → Abrir Mesmo Assim**). Isso só precisa ser feito uma vez por versão.

### Opção 3: Compilação Manual a partir do Código-Fonte

#### Por que usar um certificado "Apple Development" fixo

O macOS vincula a permissão de **Acessibilidade** (`Ajustes do Sistema → Privacidade e Segurança → Acessibilidade`) à assinatura do app. Builds assinados de forma ad-hoc (`-`) mudam de assinatura a cada compilação, fazendo o macOS invalidar a permissão de Acessibilidade toda vez que você recompila.

Para preservar a permissão entre builds:

1. **Recomendado (certificado Apple Development):**
   - Abra o Xcode → **Settings → Accounts** → faça login com seu Apple ID (contas gratuitas funcionam!) → clique em **Manage Certificates…** → **+** → **Apple Development**.
   - Confirme no Terminal:
     ```bash
     security find-identity -v -p codesigning
     ```
   - O script `Scripts/bundle-app.sh` detecta automaticamente o primeiro certificado `"Apple Development: ..."`, ou você pode especificá-lo manualmente:
     ```bash
     CARON_SIGN_IDENTITY="Apple Development: Seu Nome (TEAMID)" Scripts/bundle-app.sh
     ```
2. **Alternativa (certificado local autoassinado fixo):**
   - Abra **Acesso às Chaves (Keychain Access) → Assistente de Certificado → Criar um Certificado…**
   - Nome: `Caron Dev Signing`, Tipo de Identidade: `Raiz Autoassinada`, Tipo de Certificado: `Assinatura de Código`.
   - Empacote com:
     ```bash
     CARON_SIGN_IDENTITY="Caron Dev Signing" Scripts/bundle-app.sh
     ```
3. **Build ad-hoc temporário (apenas para testes pontuais):**
   ```bash
   Scripts/bundle-app.sh --allow-adhoc
   ```

### Compilar, empacotar e rodar

```bash
# Rodar testes unitários e de integração
swift test

# Compilar e assinar Caron.app (use --universal para Apple Silicon + Intel)
Scripts/bundle-app.sh

# Iniciar o app na barra de menus
open build/Caron.app

# Gerar pacote de release assinado + SHA-256 + appcast.xml EdDSA (falha se a chave Sparkle não existir)
Scripts/release.sh --version 1.0.0 --universal

# Build apenas de teste local sem assinatura Sparkle
Scripts/release.sh --version 1.0.0 --allow-unsigned-updates --allow-adhoc
```

Para configurar as chaves EdDSA do Sparkle (`Scripts/sparkle-setup-keys.sh`), assinatura **Developer ID Application**, notarização com `notarytool` e o teste local ponta a ponta (`Scripts/test-sparkle-update.sh`), consulte [docs/distribution.md](distribution.md), [docs/update-testing.md](update-testing.md) e o [CHANGELOG.md](../CHANGELOG.md).

---

## Instalação e Desinstalação nos Shells

Use a CLI `caron` empacotada no app:

```bash
# Zsh (~/.zshrc)
./build/Caron.app/Contents/MacOS/caron install --shell zsh

# Bash >= 4.3 (~/.bashrc ou ~/.bash_profile)
./build/Caron.app/Contents/MacOS/caron install --shell bash

# Fish 3.6+ / 4.x (~/.config/fish/config.fish)
./build/Caron.app/Contents/MacOS/caron install --shell fish
```

O comando `caron install`:
1. Detecta a versão do shell (avisando se apenas o `/bin/bash` 3.2 do macOS estiver presente) e mostra exatamente o bloco a ser adicionado.
2. Pede sua confirmação explícita (`[y/N]`).
3. Cria um backup com data/hora (`*.caron-backup.<timestamp>`).
4. Instala `~/.config/caron/init.<shell>` e adiciona o bloco **depois** das ferramentas existentes, mantendo compatibilidade com `ng completion`, `compinit`, `oh-my-zsh`, `zsh-autosuggestions`, `starship`, `bash-preexec`, `~/.inputrc` e `fzf`.

Verificar o status ou rodar diagnóstico completo (sem dados pessoais) a qualquer momento:

```bash
caron doctor          # saída legível com ✓/✗ e dicas de correção (home trocada por ~)
caron doctor --json   # saída estruturada em JSON
caron status          # resumo rápido de conexão e hooks
```

Desfazer tudo de forma limpa (um shell específico ou todos; cria backups, remove os blocos e apaga `~/.config/caron/init.*`):

```bash
./build/Caron.app/Contents/MacOS/caron uninstall             # remove todos os shells instalados
./build/Caron.app/Contents/MacOS/caron uninstall --shell bash
```

---

## Desempenho e Benchmarks

Execute a suíte de benchmark reproduzível a qualquer momento:

```bash
swift run -c release caron-bench --check
```

Medições em Apple Silicon (macOS, build release, 1.468 specs / `caron-specs.pack` de 8,2 MB):
- **Abertura (`SpecPackReader` mmap + warm-up de 4 specs):** ~22,6 ms no total, ~18,2 MB de RSS.
- **Sugestões estáticas (meta p95 < 50 ms):** `0,03 ms` (catálogo `cd`) até `4,87 ms` (`aws `), com `git ` em `0,84 ms` p95.
- **Sugestões com generators (meta p95 < 100 ms):** `git push origin ` `7,77 ms` frio / `0,23 ms` aquecido; `npm run ` `11,61 ms` frio / `0,49 ms` aquecido; `make ` `13,74 ms` frio / `1,03 ms` aquecido.
- **Memória RSS após 50 specs variadas + 2.200 avaliações:** ~52,4 MB (limitada por cache LRU no JSC + `autoreleasepool`).

---

## Permissões Necessárias

- **Acessibilidade (`Ajustes do Sistema → Privacidade e Segurança → Acessibilidade`):**
  Usada exclusivamente para ler as coordenadas do cursor na tela no `Terminal.app` e no `iTerm2` e para ocultar o menu automaticamente quando a janela se move, redimensiona ou perde o foco. Ao abrir pela primeira vez sem a permissão, o Caron exibe uma tela de onboarding explicando o passo a passo.

---

## Como Criar Temas

Você pode editar qualquer tema visualmente em **Caron → Preferences… → Themes** com pré-visualização ao vivo, duplicar um tema padrão para criar um JSON personalizado, ou salvar um arquivo `.json` diretamente em `~/Library/Application Support/Caron/Themes/`:

```json
{
  "id": "meu-tema",
  "name": "Meu Tema",
  "appearance": "dark",
  "blurMaterial": "hudWindow",
  "colors": {
    "background": "#131926D9",
    "footerBackground": "#0D121DE6",
    "selection": "#38BDF82E",
    "selectionBorder": "#38BDF866",
    "primaryText": "#F8FAFC",
    "secondaryText": "#94A3B8",
    "descriptionText": "#CBD5E1",
    "border": "#334155A6",
    "accent": "#38BDF8",
    "matchHighlight": "#5EEAD4"
  },
  "typography": {
    "fontFamily": "SF Mono",
    "fontSize": 13,
    "secondaryFontSize": 12,
    "descriptionFontSize": 11.5
  },
  "metrics": {
    "cornerRadius": 10,
    "width": 430,
    "rowHeight": 28,
    "maxVisibleItems": 8,
    "opacity": 0.96
  }
}
```

Valores aceitos em `blurMaterial`: `"popover"`, `"hudWindow"`, `"menu"`, `"sidebar"`. Cores em formato hexadecimal `#RRGGBB` ou `#RRGGBBAA`.

---

## Como Contribuir

Contribuições são muito bem-vindas! Veja o guia completo em **[CONTRIBUTING.md](../CONTRIBUTING.md)**. Regras principais ao enviar PRs:
1. Mantenha tudo local-first (sem telemetria nem chamadas de rede sem opt-in).
2. Adicione testes para alterações no parser, escaping, motor de specs, hooks de shell ou diagnóstico (`swift test`) e valide `swift run -c release caron-bench --check`.
3. Garanta compilação limpa em Swift 6 com concorrência estrita.
4. Para recompilar todas as specs do `withfig/autocomplete`: `node Scripts/compile-specs.mjs <pasta-src-withfig> Sources/SpecEngine/Resources/Specs --all`.

---

## Licença e Atribuição

- O Caron é distribuído sob a **Licença MIT** — veja [LICENSE](../LICENSE).
- As especificações de autocomplete (`Sources/SpecEngine/Resources/Specs/caron-specs.pack`) são compiladas do projeto open source [`withfig/autocomplete`](https://github.com/withfig/autocomplete) sob a **Licença MIT** (Copyright (c) 2021 Hercules Labs Inc.) — veja [THIRD_PARTY_LICENSES.md](../THIRD_PARTY_LICENSES.md).
- Atualizações automáticas opcionais assinadas com EdDSA usam [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle) sob a **Licença MIT** — veja [THIRD_PARTY_LICENSES.md](../THIRD_PARTY_LICENSES.md).
