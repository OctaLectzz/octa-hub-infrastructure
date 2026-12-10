import json
import subprocess

sql = (
    "SELECT json_agg(json_build_object("
    "'id', id, 'name', name, 'active', active, 'nodes', nodes, 'settings', settings"
    ")) FROM workflow_entity;"
)
raw = subprocess.check_output(
    ["docker", "exec", "-i", "n8n-postgres", "psql", "-U", "n8n_admin", "-d", "n8n", "-tAc", sql]
).decode()
wfs = json.loads(raw)
print(f"Total workflows scanned: {len(wfs)}")

removed_types = {
    "n8n-nodes-base.function",
    "n8n-nodes-base.functionItem",
    "n8n-nodes-base.itemLists",
    "@n8n/n8n-nodes-langchain.code",
    "n8n-nodes-base.cron",
    "n8n-nodes-base.interval",
    "n8n-nodes-base.htmlExtract",
    "n8n-nodes-base.icalendar",
    "n8n-nodes-base.moveBinaryData",
    "n8n-nodes-base.readBinaryFile",
    "n8n-nodes-base.readBinaryFiles",
    "n8n-nodes-base.writeBinaryFile",
    "n8n-nodes-base.readPDF",
    "n8n-nodes-base.workflowTrigger",
    "n8n-nodes-base.orbit",
    "n8n-nodes-base.openAi",
    "@n8n/n8n-nodes-langchain.openAiAssistant",
    "@n8n/n8n-nodes-langchain.toolHttpRequest",
    "@n8n/n8n-nodes-langchain.toolSerpApi",
    "@n8n/n8n-nodes-langchain.manualChatTrigger",
    "@n8n/n8n-nodes-langchain.memoryChatMessagesRetriever",
    "@n8n/n8n-nodes-langchain.memoryMotorhead",
    "@n8n/n8n-nodes-langchain.memoryZep",
    "@n8n/n8n-nodes-langchain.documentBinaryInputLoader",
    "@n8n/n8n-nodes-langchain.documentJsonInputLoader",
    "@n8n/n8n-nodes-langchain.documentGithubLoader",
    "@n8n/n8n-nodes-langchain.vectorStoreInMemoryInsert",
    "@n8n/n8n-nodes-langchain.vectorStoreInMemoryLoad",
    "@n8n/n8n-nodes-langchain.vectorStorePineconeInsert",
    "@n8n/n8n-nodes-langchain.vectorStorePineconeLoad",
    "@n8n/n8n-nodes-langchain.vectorStoreSupabaseInsert",
    "@n8n/n8n-nodes-langchain.vectorStoreSupabaseLoad",
    "@n8n/n8n-nodes-langchain.vectorStoreZep",
    "@n8n/n8n-nodes-langchain.vectorStoreZepInsert",
    "@n8n/n8n-nodes-langchain.vectorStoreZepLoad",
    "@n8n/n8n-nodes-langchain.aiTransform",
}

all_types = {}
findings = []
for wf in wfs:
    blob = json.dumps(wf["nodes"] or [])
    if "$getPairedItem" in blob:
        findings.append((wf["id"], wf["name"], wf["active"], "BREAKING HELPER $getPairedItem"))
    if "$evaluateExpression" in blob:
        findings.append((wf["id"], wf["name"], wf["active"], "INFO HELPER $evaluateExpression"))
    for n in (wf["nodes"] or []):
        t = n.get("type", "")
        tv = n.get("typeVersion")
        nname = n.get("name", "")
        all_types[f"{t}@v{tv}"] = all_types.get(f"{t}@v{tv}", 0) + 1
        if t in removed_types:
            findings.append((wf["id"], wf["name"], wf["active"], f"REMOVED NODE {t} ({nname})"))
        if t == "n8n-nodes-base.executeWorkflow":
            src = (n.get("parameters") or {}).get("source")
            if src in ("localFile", "url"):
                findings.append((wf["id"], wf["name"], wf["active"], f"BREAKING ExecuteWorkflow source={src}"))
        if t == "@n8n/n8n-nodes-langchain.agent" and (tv is not None and float(tv) < 2):
            findings.append((wf["id"], wf["name"], wf["active"], f"BREAKING AI Agent v{tv} ({nname})"))
        if t == "n8n-nodes-base.editImage" and str(tv) in ("1", "1.1"):
            findings.append((wf["id"], wf["name"], wf["active"], f"BREAKING Edit Image v{tv} ({nname})"))
        if n.get("alwaysOutputData") and t in ("n8n-nodes-base.if", "n8n-nodes-base.switch"):
            findings.append((wf["id"], wf["name"], wf["active"], f"BEHAVIOR alwaysOutputData=true on {t} ({nname})"))
        if t == "n8n-nodes-base.gmailTrigger" and (tv is not None and float(tv) < 1.4):
            findings.append((wf["id"], wf["name"], wf["active"], f"BEHAVIOR gmailTrigger v{tv} -> runs as v1.4 ({nname})"))
        if t == "@n8n/n8n-nodes-langchain.chatTrigger":
            findings.append((wf["id"], wf["name"], wf["active"], f"BEHAVIOR chatTrigger v{tv} ({nname})"))
        if t in ("n8n-nodes-base.slack", "n8n-nodes-base.slackTrigger"):
            findings.append((wf["id"], wf["name"], wf["active"], f"SECURITY Slack node {t} ({nname})"))
        if t == "n8n-nodes-base.code" and (n.get("parameters") or {}).get("language") == "python":
            findings.append((wf["id"], wf["name"], wf["active"], f"INFO Python Code node ({nname})"))

print("Findings:", len(findings))
for f in findings:
    print(" ", f)
print("\nDistinct node@version inventory:")
for k, v in sorted(all_types.items()):
    print(f"  {k}: {v}")
