/* CyberMyth OS installer slideshow -- Surface Pro 12.
 *
 * Adapted from calamares-settings-debian's show.qml (GPL-3+). Kept to a single
 * slide on purpose: the Presentation/Slide API is the part most likely to
 * shift between Calamares releases, and a QML error here shows a blank pane
 * for the whole install rather than failing loudly.
 */

import QtQuick 2.0;
import calamares.slideshow 1.0;

Presentation
{
    id: presentation

    Timer {
        interval: 20000
        repeat: true
        onTriggered: presentation.goToNextSlide()
    }

    Slide {
        Image {
            id: background1
            // The same mark the welcome page shows (branding.desc
            // productWelcome), so the install screen stays on-brand instead of
            // showing a second, unrelated image.
            source: "cm-logo-text-256-flat.png"
            // A Qt Quick Image with no sourceSize decodes at FULL resolution
            // before scaling, so the decode is capped at the file's own size.
            sourceSize.width: 752
            sourceSize.height: 256
            width: 467; height: 159
            fillMode: Image.PreserveAspectFit
            anchors.centerIn: parent
        }
        Text {
            anchors.horizontalCenter: background1.horizontalCenter
            anchors.top: background1.bottom
            text: qsTr("Welcome to CyberMyth OS.<br/>"+
                  "The rest of the installation is automated and should complete in a few minutes.")
            wrapMode: Text.WordWrap
            width: 600
            horizontalAlignment: Text.Center
        }
    }
}
