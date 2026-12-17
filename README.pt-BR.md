# Caron

> Autocomplete visual nativo no estilo IDE para terminais no macOS. Open source (MIT), 100% local, sem telemetria.

*[Read in English](README.md)*

<p align="center">
  <img src="Assets/Demo/caron-demo.gif" alt="Caron sugerindo pastas, subcomandos e branches do git e scripts do npm no Terminal.app" width="800">
</p>

O **Caron** é um aplicativo leve de barra de menus para macOS escrito em Swift 6 que exibe uma caixa flutuante nativa de sugestões logo abaixo do cursor do terminal — com ícones reais do Finder (respeitando cores personalizadas das pastas), tags coloridas do Finder, SF Symbols, argumentos esperados, descrições e temas em JSON.

---

## Recursos (Fase 1 — MVP)

- **Visual nativo do macOS:** `NSPanel` sem borda e não ativante (nunca rouba o foco do terminal) com blur nativo (`NSVisualEffectView`), cantos arredondados e troca automática entre modo claro e escuro do macOS (4 temas originais incluídos: `Caron Mist`, `Caron Slate`, `Caron Ink`, `Caron Aurora`).
- **Integração Zsh sem travamentos:** Usa os módulos nativos `zsh/net/socket`, `zsh/system`, `zsh/zselect` e `zle -F` sobre um Unix domain socket privado do usuário (`$TMPDIR/caron.sock`, com fallback para `/tmp/caron-<uid>/ipc.sock` caso `$TMPDIR` exceda 104 bytes). Se o app não estiver rodando, o shell funciona normalmente sem erros nem atrasos.
- **Navegação previsível no teclado:**
  - O keymap temporário `caron-menu` só é ativado quando o menu está aberto.
  - Com o `BUFFER` vazio, o menu **nunca abre**, preservando `↑`/`↓` para navegar o histórico do shell.
  - `Tab` aceita a sugestão destacada.
  - `Enter` só aceita se você tiver navegado explicitamente com `↑`/`↓` naquele menu; caso contrário, fecha o menu e executa a linha normalmente.
  - **O Caron nunca executa comandos** — apenas insere texto escapado com segurança no `BUFFER`.
- **Specs reais do `withfig/autocomplete` no JavaScriptCore:** Executa specs JavaScript compiladas para `git`, `npm`, `cd` e `ls` localmente no Apple `JavaScriptCore`, com bloqueio estrito de comandos de rede nos generators, timeout e cache invalidado por `mtime`/TTL (`git push origin ` lista branches locais em < 100 ms).
- **Escaping seguro para Zsh:** Escapa espaços, aspas, `$`, `` ` ``, `(`, `)`, `&`, `;`, `*`, `?`, `~` no meio de nomes e preserva Unicode (acentos, CJK, emojis) intactos.
- **Ícones e tags do Finder:** Usa `NSWorkspace.shared.icon(forFile:)` para preservar ícones e cores personalizados das pastas no Finder, além de exibir as tags coloridas do Finder e SF Symbols para subcomandos, flags, branches, remotes e scripts.
- **Terminais suportados (Fase 1):** `Terminal.app` e `iTerm2` via Accessibility API (`AXUIElement` + `kAXBoundsForRangeParameterizedAttribute`), com fallback geométrico (frame da janela + linha/coluna + tamanho da fonte).

---

## Privacidade

- **100% Local:** O Caron nunca envia dados para a internet. Qualquer generator de spec que tente invocar comandos de rede (`curl`, `wget`, `ssh`, etc.) é bloqueado no `GeneratorRunner`.
- **Sem log de comandos:** O conteúdo do `BUFFER`, diretórios e argumentos nunca são gravados em log por padrão.
- **Socket privado:** Criado em `$TMPDIR` com permissão `0600`.

---

## Requisitos

- macOS 14.0 (Sonoma) ou superior (Apple Silicon e Intel)
- Swift 6.0+ / Xcode Command Line Tools
- Zsh 5.9+ (padrão do macOS)

---

## Compilação e Assinatura em Desenvolvimento

### Por que usar um certificado "Apple Development" fixo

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
```

---

## Instalação e Desinstalação no Zsh

Use a CLI `caron` empacotada no app:

```bash
./build/Caron.app/Contents/MacOS/caron install
```

O comando `caron install`:
1. Mostra exatamente o bloco que será adicionado ao final do `~/.zshrc`.
2. Pede sua confirmação explícita (`[y/N]`).
3. Cria um backup com data/hora (`~/.zshrc.caron-backup.<timestamp>`).
4. Instala `~/.config/caron/init.zsh` e adiciona o bloco **depois** dos completions existentes no `~/.zshrc`, mantendo compatibilidade total com `source <(ng completion script)`, `compinit`, `oh-my-zsh`, `zsh-autosuggestions` e `fzf`.

Verificar o status a qualquer momento:

```bash
./build/Caron.app/Contents/MacOS/caron status
```

Desfazer tudo de forma limpa (cria backup, remove o bloco do `~/.zshrc` e apaga `~/.config/caron/init.zsh`):

```bash
./build/Caron.app/Contents/MacOS/caron uninstall
```

---

## Permissões Necessárias

- **Acessibilidade (`Ajustes do Sistema → Privacidade e Segurança → Acessibilidade`):**
  Usada exclusivamente para ler as coordenadas do cursor na tela no `Terminal.app` e no `iTerm2` e para ocultar o menu automaticamente quando a janela se move, redimensiona ou perde o foco. Ao abrir pela primeira vez sem a permissão, o Caron exibe uma tela de onboarding explicando o passo a passo.

---

## Como Criar Temas

Os temas são arquivos JSON simples. Salve um arquivo `.json` em `~/Library/Application Support/Caron/Themes/` e reinicie o Caron:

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

Contribuições são muito bem-vindas! Ao enviar PRs:
1. Mantenha tudo 100% local (sem chamadas de rede nem telemetria).
2. Adicione testes para alterações no parser, escaping, motor de specs ou protocolo IPC (`swift test`).
3. Garanta compilação limpa em Swift 6 com concorrência estrita.
4. Para recompilar specs do `withfig/autocomplete`: `node Scripts/compile-specs.mjs <pasta-src-withfig> Sources/SpecEngine/Resources/Specs <spec...>`.

---

## Licença e Atribuição

- O Caron é distribuído sob a **Licença MIT** — veja [LICENSE](LICENSE).
- As especificações de autocomplete (`git`, `npm`, `cd`, `ls`) são compiladas do projeto open source [`withfig/autocomplete`](https://github.com/withfig/autocomplete) sob a **Licença MIT** (Copyright (c) 2021 Hercules Labs Inc.) — veja [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
