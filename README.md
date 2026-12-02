# Coffee

Three independent native macOS apps in one repository. All require macOS 13 or later and Xcode Command Line Tools, with no third-party dependencies.

| App | Purpose | Implementation |
| --- | --- | --- |
| [Coffee](Coffee/README.md) | Keep your Mac awake for a chosen duration using `caffeinate`. | Swift and AppKit |
| [CoffeeUsage](CoffeeUsage/README.md) | Track coding-agent usage with a resource-efficient implementation of the CodexBar idea. | C++ core, Swift shell / AppKit |
| [CoffeePlayer](CoffeePlayer/README.md) | Play local audio files from a one-window player. | C++ core, Swift shell / AppKit |

## Build and run

Requires Node.js and npm to run the commands below. No `npm install` is needed. From the repository root:

```sh
npm run build           # build all three apps
npm run build:coffee    # build Coffee
npm run build:coffeeusage # build CoffeeUsage
npm run build:coffeeplayer # build CoffeePlayer
npm run run:coffee      # build and launch Coffee
npm run run:coffeeusage # build and launch CoffeeUsage
npm run run:coffeeplayer # build and launch CoffeePlayer
```

App bundles are built into each app's own directory:

- `Coffee/build/Coffee.app`
- `CoffeeUsage/build/CoffeeUsage.app`
- `CoffeePlayer/build/CoffeePlayer.app`

Copy any bundle to `/Applications` to install it. See each app's README for its standalone build commands and usage details.

## Layout

```text
Coffee/       # source, assets, metadata, and build script
CoffeeUsage/  # source, assets, metadata, and build script
CoffeePlayer/ # source, metadata, and build script
package.json  # build and app commands
```

Each app owns its build and can be developed independently. Generated `build/` directories are ignored. CoffeeUsage preserves its original UsageBar storage identifiers to retain existing user data.
