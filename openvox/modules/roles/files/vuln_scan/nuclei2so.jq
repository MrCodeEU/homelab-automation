# Nuclei JSONL (read with jq -s) to SecObserve's own import format, for
# so-import.sh. SecObserve has no Nuclei parser, and Nuclei's SARIF export
# does not import (results are kind "open", SecObserve takes only "fail",
# and the location is "." instead of the URL). Identity in SecObserve is
# title + endpoint, so the matcher name goes into scanner_observation_id.
{
  format: "SecObserve",
  observations: [ .[] | {
    title: (.info.name + " (" + .["template-id"] + ")"),
    description: ((.info.description // "") + (if .["extracted-results"] then "\n\nExtracted: " + (.["extracted-results"] | join(", ")) else "" end)),
    parser_severity: ({info: "None", low: "Low", medium: "Medium", high: "High", critical: "Critical"}[.info.severity] // "Unknown"),
    scanner_observation_id: (.["template-id"] + (if .["matcher-name"] then ":" + .["matcher-name"] else "" end)),
    vulnerability_id: (.info.classification["cve-id"][0]? // null),
    cwe: ((.info.classification["cwe-id"][0]? // "") | ltrimstr("cwe-") | tonumber? // null),
    cvss3_score: (.info.classification["cvss-score"] // null),
    cvss3_vector: (.info.classification["cvss-metrics"] // null),
    origin_endpoint_url: .["matched-at"],
    scanner: "Nuclei",
    reference: ([.info.reference[]? | select(type == "string")][0] // null)
  } ]
}
