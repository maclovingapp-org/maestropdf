//! The tool catalogue and command registry, as data, so the app builds the All tools panel,
//! menus and command search from the same tables the engine defines.

use pdfcraft_engine::catalog::{Availability, TOOL_CATEGORIES, TOOL_GROUPS};
use pdfcraft_engine::commands::{COMMANDS, command, is_enabled};

use crate::{BridgeError, Engine, doc};

#[derive(Clone, Debug, uniffi::Enum)]
pub enum ToolAvailability {
    Ready,
    Planned { milestone: String },
    Provider,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ToolItemInfo {
    pub label: String,
    /// Lucide icon name from the engine; the app maps it to an SF Symbol.
    pub icon: String,
    pub command: String,
    pub availability: ToolAvailability,
    pub actions: Vec<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ToolSectionInfo {
    pub title: String,
    pub items: Vec<ToolItemInfo>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ToolGroupInfo {
    pub id: String,
    pub label: String,
    pub icon: String,
    pub hue_red: u8,
    pub hue_green: u8,
    pub hue_blue: u8,
    pub badge: Option<String>,
    pub availability: ToolAvailability,
    pub sections: Vec<ToolSectionInfo>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ToolCategoryInfo {
    pub label: String,
    pub groups: Vec<String>,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct ShortcutInfo {
    pub command: bool,
    pub shift: bool,
    pub control: bool,
    pub key: String,
}

#[derive(Clone, Debug, uniffi::Record)]
pub struct CommandInfo {
    pub id: String,
    pub label: String,
    pub menu: Option<String>,
    pub shortcut: Option<ShortcutInfo>,
    pub in_text: bool,
    pub icon: String,
}

fn availability(a: Availability) -> ToolAvailability {
    match a {
        Availability::Ready => ToolAvailability::Ready,
        Availability::Planned(m) => ToolAvailability::Planned { milestone: m.to_owned() },
        Availability::Provider => ToolAvailability::Provider,
    }
}

/// Every tool group of the All tools panel, in the engine's order.
#[uniffi::export]
pub fn tool_groups() -> Vec<ToolGroupInfo> {
    TOOL_GROUPS
        .iter()
        .map(|g| ToolGroupInfo {
            id: g.id.to_owned(),
            label: g.label.to_owned(),
            icon: g.icon.to_owned(),
            hue_red: g.hue[0],
            hue_green: g.hue[1],
            hue_blue: g.hue[2],
            badge: g.badge.map(str::to_owned),
            availability: availability(g.availability),
            sections: g
                .sections
                .iter()
                .map(|s| ToolSectionInfo {
                    title: s.title.to_owned(),
                    items: s
                        .items
                        .iter()
                        .map(|i| ToolItemInfo {
                            label: i.label.to_owned(),
                            icon: i.icon.to_owned(),
                            command: i.command.to_owned(),
                            availability: availability(i.availability),
                            actions: i.actions.iter().map(|a| (*a).to_owned()).collect(),
                        })
                        .collect(),
                })
                .collect(),
        })
        .collect()
}

#[uniffi::export]
pub fn tool_categories() -> Vec<ToolCategoryInfo> {
    TOOL_CATEGORIES
        .iter()
        .map(|c| ToolCategoryInfo { label: c.label.to_owned(), groups: c.groups.iter().map(|g| (*g).to_owned()).collect() })
        .collect()
}

/// Every command of the registry (menus, shortcuts, command search).
#[uniffi::export]
pub fn commands() -> Vec<CommandInfo> {
    COMMANDS
        .iter()
        .map(|c| CommandInfo {
            id: c.id.to_owned(),
            label: c.label.to_owned(),
            menu: c.menu.map(str::to_owned),
            shortcut: c.shortcut.map(|s| ShortcutInfo { command: s.command, shift: s.shift, control: s.mac_ctrl, key: s.key.to_owned() }),
            in_text: c.in_text,
            icon: c.icon.to_owned(),
        })
        .collect()
}

#[uniffi::export]
impl Engine {
    /// The ids of the commands that are enabled for `document` (or with none open), by the same
    /// rules the engine applies (security permissions, comments present, …).
    pub fn enabled_commands(&self, document: Option<u64>) -> Result<Vec<String>, BridgeError> {
        let session = self.lock()?;
        let active = document.map(doc);
        Ok(COMMANDS.iter().filter(|c| is_enabled(c, &session, active)).map(|c| c.id.to_owned()).collect())
    }

    /// The command's label for the current state (Undo/Redo name what they undo).
    pub fn command_label(&self, id: String, document: Option<u64>) -> Result<Option<String>, BridgeError> {
        let session = self.lock()?;
        Ok(command(&id).map(|spec| pdfcraft_engine::commands::current_label(spec, &session, document.map(doc))))
    }
}
