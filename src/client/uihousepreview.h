/*
 * Copyright (c) 2010-2026 OTClient <https://github.com/edubart/otclient>
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in
 * all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
 * THE SOFTWARE.
 */

#pragma once

#include "declarations.h"
#include <framework/ui/uiwidget.h>
#include <vector>

class UIHousePreview final : public UIWidget
{
public:
    UIHousePreview() = default;

    void drawSelf(DrawPoolType drawPane) override;
    void clearPreview();
    void setPreviewSize(int width, int height, int floors);
    void setPreviewMapPosition(int x, int y, int z);
    void setPreviewCameraPosition(int x, int y, int z);
    void fitPreview();
    void centerPreviewOnTiles();
    void setPreviewFloor(int floor);
    int getPreviewFloor() const { return m_selectedFloor; }
    void changePreviewZoom(int steps);
    void panPreview(int x, int y);
    void panPreviewPixels(int x, int y);
    void centerPreview();
    void resetPreviewNavigation();
    // Returns whether the tile had anything drawable
    bool addPreviewTile(int index, const std::vector<int>& itemIds, const std::vector<int>& subTypes, const std::vector<int>& subTypeKinds, int floor);

protected:
    bool onMouseMove(const Point& mousePos, const Point& mouseMoved) override;
    bool onMousePress(const Point& mousePos, Fw::MouseButton button) override;
    bool onMouseRelease(const Point& mousePos, Fw::MouseButton button) override;
    bool onMouseWheel(const Point& mousePos, Fw::MouseWheelDirection direction) override;

private:
    float getPreviewFitScale();
    int getPreviewTilePixelSize();
    void zoomPreviewAt(int steps, const Point& anchor);
    void advancePreviewZoom(uint64_t generation);
    void setDisplayedZoom(float zoom, const Point& anchor);
    std::vector<TilePtr> m_tiles;
    int m_width{ 0 };
    int m_height{ 0 };
    int m_floors{ 0 };
    int m_selectedFloor{ 7 };
    float m_zoomFactor{ 1.f };
    float m_targetZoomFactor{ 1.f };
    float m_zoomStartFactor{ 1.f };
    int64_t m_zoomStartTicks{ 0 };
    uint64_t m_zoomGeneration{ 0 };
    Point m_zoomAnchor;
    Position m_mapPosition;
    Position m_cameraPosition;
    Position m_homeCameraPosition;
    bool m_hasMapPosition{ false };
    bool m_dragging{ false };
    bool m_dragMoved{ false };
    Point m_dragStartPosition;
    Point m_lastMousePosition;
    // Screen-axis displacement in tiles, independent of zoom and widget size.
    PointF m_panOffset;
    PointF m_centerOffset;
    int m_fitWidth{ 0 };
    int m_fitHeight{ 0 };
};
