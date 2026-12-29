# Coffee

Four independent native macOS apps in one repository. All require macOS 13 or later and Xcode Command Line Tools, with no third-party dependencies.

| App | Purpose | Implementation |
| --- | --- | --- |
| [Coffee](Coffee/README.md) | Keep your Mac awake for a chosen duration using `caffeinate`. | Swift and AppKit |
| [CoffeeUsage](CoffeeUsage/README.md) | Track coding-agent usage with a resource-efficient implementation of the CodexBar idea. | C++ core, Swift shell / AppKit |
| [CoffeePlayer](CoffeePlayer/README.md) | Play local audio files from a one-window player. | C++ core, Swift shell / AppKit |
| [CoffeeReader](CoffeeReader/README.md) | Read EPUB, PDF, and text books from one simple list. | Swift and AppKit |

## Build and run

Requires Node.js and npm to run the commands below. No `npm install` is needed. From the repository root:

```sh
npm run build           # build all four apps
npm run build:coffee    # build Coffee
npm run build:coffeeusage # build CoffeeUsage
npm run build:coffeeplayer # build CoffeePlayer
npm run build:coffeereader # build CoffeeReader
npm run run:coffee      # build and launch Coffee
npm run run:coffeeusage # build and launch CoffeeUsage
npm run run:coffeeplayer # build and launch CoffeePlayer
npm run run:coffeereader # build and launch CoffeeReader
npm run test:coffeereader # run the CoffeeReader end-to-end checks
```

App bundles are built into each app's own directory:

- `Coffee/build/Coffee.app`
- `CoffeeUsage/build/CoffeeUsage.app`
- `CoffeePlayer/build/CoffeePlayer.app`
- `CoffeeReader/build/CoffeeReader.app`

Copy any bundle to `/Applications` to install it. See each app's README for its standalone build commands and usage details.

## Layout

```text
Coffee/       # source, assets, metadata, and build script
CoffeeUsage/  # source, assets, metadata, and build script
CoffeePlayer/ # source, metadata, and build script
CoffeeReader/ # source, assets, metadata, tests, and build script
package.json  # build and app commands
```

Each app owns its build and can be developed independently. Generated `build/` directories are ignored. CoffeeUsage preserves its original UsageBar storage identifiers to retain existing user data.
