pub mod legacy;
pub mod packet;
#[cfg(test)]
mod reference;
pub mod remap;
pub mod tag;
pub mod translate;

use std::{
    borrow::Cow,
    sync::atomic::{AtomicU64, Ordering},
};

use pumpkin_data::packet::CURRENT_MC_VERSION;
use pumpkin_util::version::JavaMinecraftVersion;

use crate::legacy::ids::clientbound::play;
use crate::packet::translator::PacketTranslator;
use crate::translate::{chunk, entity_data, tags};

/// Whether the native translators have a packet table for this protocol.
#[must_use]
pub fn translates(version: JavaMinecraftVersion) -> bool {
    version != CURRENT_MC_VERSION && legacy::KNOWN_VERSIONS.contains(&version)
}

type Packet<B> = (i32, B);

/// Entity translation state owned by one Java connection.
pub struct Viewer(u128);

impl Viewer {
    #[must_use]
    pub fn new(version: JavaMinecraftVersion) -> Option<Self> {
        static NEXT_VIEWER: AtomicU64 = AtomicU64::new(1);
        if !translates(version) {
            return None;
        }
        let id = u128::from(NEXT_VIEWER.fetch_add(1, Ordering::Relaxed));
        entity_data::join_viewer(id);
        Some(Self(id))
    }

    /// Translates a play packet and emits any additional packets required by the client.
    #[must_use]
    pub fn outgoing<'a>(
        &self,
        id: i32,
        payload: &'a [u8],
        version: JavaMinecraftVersion,
    ) -> Option<(Packet<Cow<'a, [u8]>>, Option<Packet<Vec<u8>>>)> {
        let packet = entity_data::for_viewer(self.0, || {
            PacketTranslator::translate_outgoing_packet(id, payload, version)
        })?;
        let extra = if id == play::LOGIN.current() {
            tags::join_tags(version).zip(PacketTranslator::translate_clientbound_packet_id(
                play::UPDATE_TAGS.current(),
                version,
            ))
        } else if id == play::LEVEL_CHUNK_WITH_LIGHT.current() {
            chunk::light_from_current(payload, version).zip(
                PacketTranslator::translate_clientbound_packet_id(
                    play::LIGHT_UPDATE.current(),
                    version,
                ),
            )
        } else {
            None
        };
        Some((packet, extra.map(|(payload, id)| (id, payload))))
    }
}

impl Drop for Viewer {
    fn drop(&mut self) {
        entity_data::forget_viewer(self.0);
    }
}
