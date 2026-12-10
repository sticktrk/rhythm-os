//! Versioned engine guidance shared by the hub contract and MCP resources.
use serde::{Deserialize, Serialize};
use std::sync::OnceLock;

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Topic {
    pub id: String,
    pub title: String,
    pub uri: String,
    pub text: String,
    pub operations: Vec<String>,
    pub scenario_tests: Vec<String>,
}

pub fn topics() -> &'static [Topic] {
    static TOPICS: OnceLock<Vec<Topic>> = OnceLock::new();
    TOPICS.get_or_init(|| {
        serde_json::from_str(include_str!("guidance.json")).expect("valid engine guidance")
    })
}

/// Fingerprint the operation contracts used to write each topic. Review the
/// guidance and its cited scenarios before updating these expected values.
pub fn operation_signatures() -> std::collections::BTreeMap<&'static str, String> {
    topics()
        .iter()
        .map(|topic| {
            let operations: Vec<_> = topic
                .operations
                .iter()
                .map(|id| {
                    super::operation_registry()
                        .iter()
                        .find(|op| &op.id == id)
                        .unwrap_or_else(|| {
                            panic!("missing operation {id} for guidance {}", topic.id)
                        })
                })
                .collect();
            (
                topic.id.as_str(),
                super::canonical_json_sha256(&serde_json::json!(operations)),
            )
        })
        .collect()
}

#[cfg(test)]
mod tests {
    #[test]
    fn topics_track_their_advertised_operations() {
        let expected: std::collections::BTreeMap<&str, String> =
            serde_json::from_str(include_str!("guidance-signatures.json")).unwrap();
        assert_eq!(super::operation_signatures(), expected,
            "Review the changed guidance, then regenerate with assistant_read_policy --guidance-signatures");
    }
}
