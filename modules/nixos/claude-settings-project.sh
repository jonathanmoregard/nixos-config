install -Dm755 @claude_settings_project_py@ $out/bin/claude-settings-project
substituteInPlace $out/bin/claude-settings-project \
  --replace-fail '#!/usr/bin/env python3' '#!@python3@/bin/python3'
PYTHONDONTWRITEBYTECODE=1 CLAUDE_SETTINGS_PROJECT_SRC=$out/bin/claude-settings-project \
  python3 -W error::ResourceWarning @test_project_py@ -v
