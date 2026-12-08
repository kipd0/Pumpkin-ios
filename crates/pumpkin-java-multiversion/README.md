# Native Java protocol translation

This crate ports the packet tables, translators and registry generator from
[Pumpkin-MC/pumpkin-java-multiversion](https://github.com/Pumpkin-MC/pumpkin-java-multiversion/tree/949075e53084f491f892d54b023ede2dc0991708)
by the Pumpkin developers. The core uses the negotiated protocol at the connection boundary.
Version 26.3 uses the original packet path.

The supported protocol table follows the upstream plugin, from 1.7.2 through 26.2. A table
entry indicates that the server attempts translation. Older clients may lose features that
have no representation in their protocol, and client testing is required for gameplay
compatibility. In particular, clients from 1.19 through 1.19.2 that send a signed nonce
instead of an encrypted verify token are rejected by Pumpkin's existing token validation.

Builds download Mojang server jars to generate registry data. Java 17 or later is needed
during the build for the older data generators. See `PUMPKIN_MINECRAFT_JAR_DIR` and
`PUMPKIN_JAVA` in [build/vanilla.rs](build/vanilla.rs). The runtime uses the compiled
tables and Rust code.

The upstream code is offered under MIT or Apache-2.0. See [MIT](LICENSE-MIT),
[Apache-2.0](LICENSE-APACHE), and [asset attribution](assets/NOTICE.md).
ViaVersion, ViaBackwards and ViaRewind mapping data is covered by the root GPL-3.0 license
where applicable.
