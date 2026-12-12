package sample.com.constructs;

import org.json.JSONObject;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.EnumSource;
import sample.com.constructs.Ide.IdeType;

import java.nio.file.Files;
import java.nio.file.Path;

import static org.junit.jupiter.api.Assertions.*;

/**
 * The IDE type picks the bootstrap script infra/scripts/ide/&lt;name&gt;.sh and is set per
 * workshop by "ide" in infra/workshops.json.
 */
public class IdeTypeTest {

    @ParameterizedTest
    @EnumSource(IdeType.class)
    void everyIdeTypeHasABootstrapScript(IdeType type) {
        Path script = Path.of("..", "scripts", "ide", type.getScriptName() + ".sh");
        assertTrue(Files.isRegularFile(script), "missing " + script);
    }

    @Test
    void everyIdeInWorkshopsJsonIsAKnownType() throws Exception {
        var workshops = new JSONObject(Files.readString(Path.of("..", "workshops.json"))).getJSONArray("workshops");
        for (int i = 0; i < workshops.length(); i++) {
            var workshop = workshops.getJSONObject(i);
            if (workshop.has("ide")) {
                String ide = workshop.getString("ide");
                assertDoesNotThrow(() -> IdeType.fromScriptName(ide), workshop.getString("template") + ": ide " + ide);
            }
        }
    }
}
