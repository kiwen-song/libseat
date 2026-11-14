// 自己选座：本次房间顺序与开始时间 → 按连续可约时长排序的座位。
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../api/models.dart';
import '../scope.dart';
import '../theme.dart';
import '../util/time.dart';
import 'bento.dart';
import 'flows.dart';
import 'fields.dart';
import 'home.dart';
import 'kit.dart';
import 'shell.dart';
import 'sheet.dart';

class SeatsPage extends StatefulWidget {
  const SeatsPage({super.key});

  @override
  State<SeatsPage> createState() => _SeatsPageState();
}

class _SeatsPageState extends State<SeatsPage> {
  int _visible = 40;

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    if (app.layoutView != null) return const _LayoutPage();
    final filter = app.seatFilter ?? app.draft;
    final targets = filter.targets;
    void editRooms() => openTargetsSheet(
      context,
      editing: targets.map((t) => t.copy()).toList(),
      showSeatNames: false,
      onApply: (list) {
        setState(() => _visible = 40);
        app.changeSeatFilter(targets: list);
      },
    );
    final blocks = <Cell>[
      Cell(
        child: GroupCard(
          children: [
            RowField(
              label: '房间',
              sub: '本次筛选，可调整优先级',
              onTap: editRooms,
              control: SelectPill(
                label: '${targets.length} 个房间',
                onTap: editRooms,
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (var i = 0; i < targets.length; i++)
                    ZChip(
                      '${i + 1} ${app.roomName(targets[i].roomId)}',
                      wrap: true,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      Cell(
        child: GroupCard(
          children: [
            RowField(
              label: '开始时间',
              control: SelectPill(
                label: filter.fixedStart,
                icon: 'clock',
                onTap: () => openTimePicker(
                  context,
                  title: '开始时间',
                  value: filter.fixedStart,
                  onPick: (start) {
                    setState(() => _visible = 40);
                    app.changeSeatFilter(start: start);
                  },
                ),
              ),
            ),
          ],
        ),
      ),
      const Cell(child: Foot('按连续可预约时长从长到短排列，最长 6 小时；时长相同时按房间优先级排列。')),
      Cell(
        child: Cta(
          app.seatSearching ? '查找中…' : '筛选座位',
          enabled: !app.seatSearching,
          onTap: () {
            setState(() => _visible = 40);
            app.searchSeats();
          },
        ),
      ),
      if (app.seatSearchError.isNotEmpty)
        Cell(
          child: ZBanner(
            app.seatSearchError,
            action: '重试',
            onAction: app.searchSeats,
          ),
        ),
      if (app.seatSearching)
        const Cell(
          child: ZCard(
            minHeight: 64,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: 12,
              children: [Spinner(), Text('正在查找可预约座位…')],
            ),
          ),
        ),
      if (app.seatOptions.isNotEmpty) ...[
        Cell(child: SecTitle('可预约座位 · ${app.seatOptions.length} 个')),
        for (final option in app.seatOptions.take(_visible))
          Cell(
            child: SeatOptionTile(
              key: ValueKey('seat-option:${option.id}'),
              option: option,
            ),
          ),
        if (app.seatOptions.length > _visible)
          Cell(
            child: Cta(
              '显示更多座位',
              kind: CtaKind.ghost,
              onTap: () => setState(() => _visible += 40),
            ),
          ),
      ] else if (!app.seatSearching && app.seatSearchError.isEmpty)
        Cell(
          child: ZCard(
            child: EmptyNote(
              app.seatSearched
                  ? '所选开始时间暂无可连续预约的座位，请调整房间或开始时间'
                  : '选择房间和开始时间后，点击“筛选座位”',
            ),
          ),
        ),
      if (app.seatOptions.isNotEmpty)
        const Cell(child: Foot('空位可能变化，预约前会再次确认所选座位和时段。')),
    ];
    return PageBody(
      head: SubHead(
        title: '自己选座',
        backLabel: '预约',
        caption: fmtDate(filter.dateMode),
        onBack: () => app.go('home'),
        action: IconBtn(
          'refresh',
          small: true,
          semantics: '刷新座位',
          onTap: app.searchSeats,
        ),
      ),
      children: blocks,
    );
  }
}

class SeatOptionTile extends StatelessWidget {
  const SeatOptionTile({super.key, required this.option});
  final SeatOption option;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final app = context.appRead;
    return ZCard(
      onTap: () => openSeatOptionSheet(context, option),
      semantics:
          '${option.name} 号座位，${option.room.name}，${option.start} 至 ${option.end}，连续可约 ${option.durationLabel}',
      padding: const EdgeInsets.all(16),
      child: Row(
        spacing: 12,
        children: [
          Container(
            width: 48,
            height: 52,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: t.greenSoft,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              option.name,
              style: T.s(20, 24, FontWeight.w700, t.greenInk, num: true),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                Text(
                  option.room.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: T.s(15, 20, FontWeight.w600, t.ink),
                ),
                Text(
                  '${option.start}–${option.end}',
                  style: T.s(14, 18, FontWeight.w500, t.ink2, num: true),
                ),
                Text(
                  placeOf(
                    app.buildingName(option.room.buildingId),
                    option.room.floor,
                  ),
                  style: T.s(12, 16, FontWeight.w400, t.ink3),
                ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: 4,
            children: [
              Text('最长', style: T.s(12, 16, FontWeight.w400, t.ink2)),
              Text(
                option.durationLabel,
                style: T.s(14, 18, FontWeight.w700, t.greenInk),
              ),
              const Chev(),
            ],
          ),
        ],
      ),
    );
  }
}

class _LayoutPage extends StatelessWidget {
  const _LayoutPage();

  @override
  Widget build(BuildContext context) {
    final app = context.app;
    final L = app.layoutView!;
    final head = SubHead(
      title: L.name,
      backLabel: '选座',
      caption:
          '${placeOf(app.buildingName(L.buildingId), L.floor)} · ${fmtDate(L.date)}',
      onBack: () {
        app.layoutView = null;
        app.go('home', 'seats');
      },
    );
    if (L.loading || L.layout == null) {
      return PageBody(
        head: head,
        children: const [
          Cell(
            child: ZCard(minHeight: 72, child: Center(child: Spinner())),
          ),
        ],
      );
    }
    if (L.layout!.rows <= 0 || L.layout!.cols <= 0 || L.layout!.cells.isEmpty) {
      return PageBody(
        head: head,
        children: const [Cell(child: ZCard(child: EmptyNote('暂无座位图数据')))],
      );
    }
    return PageBody(
      head: head,
      children: [Cell(child: _SeatMap(layout: L.layout!))],
    );
  }
}

class _SeatMap extends StatelessWidget {
  const _SeatMap({required this.layout});
  final SeatLayout layout;

  @override
  Widget build(BuildContext context) {
    final t = context.tok;
    final cols = math.min(100, layout.cols), rows = math.min(100, layout.rows);
    return ZCard(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, c) {
              // grid-template-columns: repeat(cols, minmax(30px, 46px))；gap 6；放不下时横向滚动。
              const gap = 6.0;
              final fit = (c.maxWidth - gap * (cols - 1)) / cols;
              final cell = fit.clamp(30.0, 46.0);
              final width = cell * cols + gap * (cols - 1);
              final grid = SizedBox(
                width: width,
                child: Column(
                  spacing: gap,
                  children: [
                    for (var r = 0; r < rows; r++)
                      Row(
                        spacing: gap,
                        children: [
                          for (var col = 0; col < cols; col++)
                            SizedBox(
                              width: cell,
                              height: cell,
                              child: _cell(
                                context,
                                layout.cells[r * 1000 + col],
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
              );
              return width > c.maxWidth
                  ? SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.all(4),
                      child: grid,
                    )
                  : Center(child: grid);
            },
          ),
          Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Wrap(
              alignment: WrapAlignment.center,
              spacing: 18,
              runSpacing: 6,
              children: [
                _legend(
                  context,
                  BoxDecoration(
                    color: t.greenSoft,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: t.green, width: 1.5),
                  ),
                  '可选',
                ),
                _legend(
                  context,
                  BoxDecoration(
                    color: t.block,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  '不可选',
                ),
                _legend(
                  context,
                  BoxDecoration(
                    color: const Color(0xFF30B0C7).withValues(alpha: .22),
                    borderRadius: BorderRadius.circular(4),
                  ),
                  '窗',
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _legend(BuildContext context, BoxDecoration deco, String label) => Row(
    mainAxisSize: MainAxisSize.min,
    spacing: 6,
    children: [
      Container(width: 12, height: 12, decoration: deco),
      Text(label, style: T.s(13, 18, FontWeight.w500, context.tok.ink2)),
    ],
  );

  Widget _cell(BuildContext context, SeatCell? c) {
    final t = context.tok;
    final app = context.appRead;
    final r = BorderRadius.circular(9);
    if (c == null || c.type == 'empty' || c.type.isEmpty) {
      return const SizedBox.shrink();
    }
    if (c.type != 'seat') {
      final color = switch (c.type) {
        'wall' => t.inset,
        'window' => const Color(0xFF30B0C7).withValues(alpha: .22),
        'door' => t.orangeSoft,
        _ => t.block,
      };
      return DecoratedBox(
        decoration: BoxDecoration(color: color, borderRadius: r),
      );
    }
    final free = app.seatSearched
        ? app.seatOptions.any(
            (seat) =>
                seat.room.id == app.layoutView?.roomId && seat.name == c.name,
          )
        : c.free;
    final label = Text(
      c.name,
      maxLines: 1,
      overflow: TextOverflow.clip,
      style: T.s(
        11,
        11,
        FontWeight.w600,
        free ? t.greenInk : t.ink3,
        num: true,
      ),
    );
    if (!free) {
      return Semantics(
        label: '${c.name} 号不可预约',
        child: Container(
          alignment: Alignment.center,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(color: t.block, borderRadius: r),
          child: FittedBox(child: label),
        ),
      );
    }
    return Pressable(
      scale: .9,
      semantics: '${c.name} 号可预约',
      onTap: () => openSeatSheet(context, c.name),
      child: Container(
        alignment: Alignment.center,
        padding: const EdgeInsets.all(2),
        decoration: BoxDecoration(
          color: t.greenSoft,
          borderRadius: r,
          border: Border.all(color: Tok.mix(t.green, .7), width: 1.5),
        ),
        child: FittedBox(child: label),
      ),
    );
  }
}
