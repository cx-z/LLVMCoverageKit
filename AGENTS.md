# LLVMCoverageKit agent routing

This [CodeCoverageHub](https://github.com/cx-z/CodeCoverageHub) component owns iOS LLVM source-based runtime collection, local persistence and explicit Run uploads. The Swift module remains `CodeCoverageKit`; the separate server owns Git diff analysis and reports.

## Repository path ownership

- Read `Documentation/MaintainerGuide.md` and the topic-specific documentation before code.
- Anchor source assets and relative tool paths to this Git repository, never cwd or a named platform parent.
- Keep external dependencies configurable; preserve absolute operator overrides and OS/app-sandbox paths.
- Do not persist developer machine paths in tracked code or source configuration.
- Validate path changes from an unrelated cwd and a copied/renamed checkout. Keep runtime data untracked.
