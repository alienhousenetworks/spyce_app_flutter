import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../core/theme/spyce_colors.dart';
import '../../data/models/user_models.dart';
import '../../data/repositories/api_repositories.dart';
import '../../shared/widgets/spyce_widgets.dart';

class MoodPage extends ConsumerStatefulWidget {
  const MoodPage({super.key});

  @override
  ConsumerState<MoodPage> createState() => _MoodPageState();
}

class _MoodPageState extends ConsumerState<MoodPage> {
  List<CatalogOption> moods = [];
  final selected = <String>{};
  bool loading = true;
  bool saving = false;
  bool loadFailed = false;
  bool hadMoods = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      loading = true;
      loadFailed = false;
    });
    final List<Object> results;
    try {
      results = await Future.wait<Object>([
        ref.read(optionsRepositoryProvider).moods(),
        ref.read(profileRepositoryProvider).getMyProfile(),
      ]);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        loading = false;
        loadFailed = true;
      });
      return;
    }
    if (!mounted) return;
    final list = results[0] as List<CatalogOption>;
    final me = results[1] as UserProfile;
    final activeKeys = me.moods.map((s) => s.trim().toLowerCase()).toSet();
    final preselected = <String>{};
    for (final m in list) {
      final nameLower = m.name.trim().toLowerCase();
      final withEmoji = m.emoji != null
          ? '${m.emoji} ${m.name}'.trim().toLowerCase()
          : '';
      if (activeKeys.contains(m.id.toLowerCase()) ||
          activeKeys.contains(nameLower) ||
          (withEmoji.isNotEmpty && activeKeys.contains(withEmoji))) {
        preselected.add(m.id);
      }
    }
    setState(() {
      moods = list;
      loadFailed = list.isEmpty;
      hadMoods = me.moods.isNotEmpty;
      selected
        ..clear()
        ..addAll(preselected.take(3));
      loading = false;
    });
  }

  Future<void> _save() async {
    // Saving with nothing chosen takes the current moods off again.
    if (selected.isEmpty && !hadMoods) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Pick up to 3 moods')),
      );
      return;
    }
    setState(() => saving = true);
    try {
      await ref
          .read(profileRepositoryProvider)
          .setMoods(selected.take(3).toList());
      if (!mounted) return;
      context.pop(true);
    } catch (_) {
      if (!mounted) return;
      setState(() => saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not save mood. Try again.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Your mood'),
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () => context.pop(),
        ),
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator(color: SpyceColors.pink))
          : loadFailed
          ? EmptyState(
              icon: Icons.cloud_off_outlined,
              title: 'Could not load moods',
              subtitle: 'Check your connection and try again.',
              action: TextButton(
                onPressed: _load,
                child: const Text('Try again'),
              ),
            )
          : Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'How are you showing up today?',
                    style: GoogleFonts.cookie(
                      fontSize: 28,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Pick up to 3. Shown on your feed card.',
                    style: TextStyle(color: SpyceColors.dark100),
                  ),
                  const SizedBox(height: 20),
                  Expanded(
                    child: SingleChildScrollView(
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: moods.map((m) {
                          final on = selected.contains(m.id);
                          return FilterChip(
                            label: Text(
                              m.emoji != null ? '${m.emoji} ${m.name}' : m.name,
                            ),
                            selected: on,
                            onSelected: (v) {
                              setState(() {
                                if (v) {
                                  if (selected.length >= 3) return;
                                  selected.add(m.id);
                                } else {
                                  selected.remove(m.id);
                                }
                              });
                            },
                            selectedColor: SpyceColors.pinkDim,
                            checkmarkColor: SpyceColors.pink,
                            labelStyle: TextStyle(
                              color: on ? SpyceColors.pinkSoft : SpyceColors.white,
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                  ),
                  SpycePrimaryButton(
                    label: selected.isEmpty && hadMoods
                        ? 'Remove mood'
                        : 'Save mood',
                    loading: saving,
                    onPressed: _save,
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: () => context.pop(),
                    child: const Text(
                      'Skip for now',
                      style: TextStyle(color: SpyceColors.dark100),
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}
