// 一次性实验（2026-11-29）：量 Flutter 3.47 的 Slider 轨道实际渲染高度。
//
// 背景：代码里 SliderTheme trackHeight 写 2.5dp，iOS 真机截图量出来却是 12px/3 = 4dp。
// 怀疑 Material 3 的 Slider 有 minimum track height（4dp），把 2.5 顶掉了。
// 跑法：flutter test test/slider_probe_test.dart --update-goldens
//      然后看 test/slider_probe.png 里三条轨道各多少像素。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('probe slider track heights', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    const heights = <double>[2.5, 1.0, 4.0];
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final h in heights)
                SizedBox(
                  width: 300,
                  child: SliderTheme(
                    data: SliderThemeData(
                      trackHeight: h,
                      thumbShape:
                          const RoundSliderThumbShape(enabledThumbRadius: 3),
                      overlayShape:
                          const RoundSliderOverlayShape(overlayRadius: 13),
                      activeTrackColor: Colors.white,
                      inactiveTrackColor: Colors.white24,
                    ),
                    child: Slider(value: 0.6, onChanged: (_) {}),
                  ),
                ),
            ],
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await expectLater(
        find.byType(Scaffold), matchesGoldenFile('slider_probe.png'));
  });
}
