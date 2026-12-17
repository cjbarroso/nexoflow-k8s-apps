# Policies for Argo CD Application resources.
# Every app must be fully automated (prune + selfHeal) so the cluster
# converges to the Git state without manual intervention.

package main

import rego.v1

is_application if input.kind == "Application"

deny contains msg if {
	is_application
	input.spec.syncPolicy.automated.prune != true
	msg := sprintf("Application/%s: syncPolicy.automated.prune must be true", [input.metadata.name])
}

deny contains msg if {
	is_application
	input.spec.syncPolicy.automated.selfHeal != true
	msg := sprintf("Application/%s: syncPolicy.automated.selfHeal must be true", [input.metadata.name])
}

# `directory.recurse: false` is the default, and Argo CD drops it when it
# writes the Application spec back. The root app then sees the child as
# drifted and re-applies it on every self-heal cycle (root permanently
# OutOfSync). Omit the field; omit `directory:` too if nothing else is in it.
app_sources contains src if {
	src := input.spec.source
}

app_sources contains src if {
	some src in input.spec.sources
}

deny contains msg if {
	is_application
	some src in app_sources
	src.directory.recurse == false
	msg := sprintf("Application/%s: remove directory.recurse: false (it is the default and keeps root OutOfSync)", [input.metadata.name])
}
