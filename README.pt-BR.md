# Caron

[![CI](https://github.com/ArturRSA19/caron/actions/workflows/ci.yml/badge.svg)](https://github.com/ArturRSA19/caron/actions/workflows/ci.yml)
[![Última versão](https://img.shields.io/github/v/release/ArturRSA19/caron)](https://github.com/ArturRSA19/caron/releases/latest)

**Autocomplete para o terminal do Mac.** Enquanto você digita, o Caron mostra um pequeno menu logo abaixo do cursor com comandos, opções, pastas, branches do git e scripts do npm, como as sugestões de um editor de código.

*[Read in English](README.md)*

<p align="center">
  <img src="Assets/Demo/caron-demo.gif" alt="Caron sugerindo pastas, subcomandos e branches do git e scripts do npm no Terminal.app" width="800">
</p>

- **Conhece mais de 700 comandos**: `git`, `npm`, `docker`, `brew`, `kubectl`, `aws` e muitos outros.
- **Visual nativo**: ícones e etiquetas coloridas reais do Finder, temas claro e escuro.
- **Privado**: tudo roda no seu Mac. Sem conta, sem rastreamento, nada é enviado para lugar nenhum.
- **Gratuito e open source** (MIT).

---

## Instalação

Você precisa do **macOS 14 (Sonoma) ou mais recente**. Funciona em Macs com chip Apple e Intel.

**Opção 1: um comando.** Cole no Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash
```

**Opção 2: download.** Baixe o `Caron-x.y.z.zip` da [versão mais recente](https://github.com/ArturRSA19/caron/releases/latest), descompacte e arraste o **Caron.app** para a pasta **Aplicativos**.

O Caron se atualiza sozinho se você permitir durante a configuração (ou quando quiser em **Preferências → General**).

### Primeira abertura

1. Abra o **Caron** pela pasta Aplicativos.
2. O macOS pode avisar que não consegue verificar o desenvolvedor (o Caron ainda não é verificado pela Apple). Vá em **Ajustes do Sistema → Privacidade e Segurança**, role até o fim e clique em **Abrir Mesmo Assim**. Isso só é preciso uma vez.
3. O **assistente de configuração** abre e guia o resto: permitir a Acessibilidade (para o Caron achar o cursor), conectar o seu shell e um teste rápido.

Pronto. Abra uma nova janela do terminal e comece a digitar, por exemplo `git ` ou `cd `.

---

## Como usar

| Tecla | O que faz |
| :--- | :--- |
| `↑` `↓` | Navega pelas sugestões |
| `Tab` | Completa com a sugestão selecionada |
| `Enter` | Executa o comando (com a sugestão selecionada, se houver uma destacada) |
| `Esc` | Fecha o menu |

O Caron fica na **barra de menus**. Por lá você liga ou desliga, escolhe um tema, reabre o assistente e abre as **Preferências** (`⌘,`) para mudar cores, fonte, tamanho e quais comandos mostram sugestões.

---

## Onde funciona

- **Terminais:** Terminal.app e iTerm2. Em fase de testes (ligue em **Preferências → Terminals**): terminal integrado do VS Code, Ghostty e WezTerm.
- **Shells:** zsh (o padrão do Mac), bash 4.3 ou mais recente e fish.

**Usa o VS Code?** Ligue-o em **Preferências → Terminals** e desligue as sugestões próprias do terminal do VS Code, para não aparecerem dois menus. O Caron mostra exatamente como.

---

## Algo não funciona?

1. Abra **Preferências → General** e clique em **Copy Diagnostics**. Ele confere tudo (permissão, configuração do shell, terminal) e nunca inclui seus comandos nem suas pastas pessoais.
2. [Abra uma issue](https://github.com/ArturRSA19/caron/issues/new/choose) e cole o resultado.

## Desinstalar

```bash
curl -fsSL https://raw.githubusercontent.com/ArturRSA19/caron/main/install.sh | bash -s -- --uninstall
```

Isso remove o app, as configurações dele e as linhas que ele adicionou na configuração do seu shell (uma cópia de segurança é mantida).

---

## Saiba mais

- **[Referência técnica](docs/TECHNICAL.pt-BR.md)**: como funciona, compilação a partir do código-fonte, detalhes de shells e terminais, o comando `caron`, temas e benchmarks.
- **[Como contribuir](CONTRIBUTING.md)**: como compilar, testar e enviar mudanças.
- **[Histórico de mudanças](CHANGELOG.md)**: o que mudou em cada versão.

## Licença

O Caron usa a [licença MIT](LICENSE). As sugestões de comandos vêm das specs do [`withfig/autocomplete`](https://github.com/withfig/autocomplete) (MIT). Veja [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
