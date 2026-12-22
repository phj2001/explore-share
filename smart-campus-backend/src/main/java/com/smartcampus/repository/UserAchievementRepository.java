package com.smartcampus.repository;

import com.smartcampus.entity.UserAchievement;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;


import java.util.List;
import java.util.Set;

public interface UserAchievementRepository extends JpaRepository<UserAchievement, Long> {

    List<UserAchievement> findByUserIdOrderByUnlockedAtDesc(Long userId);

    boolean existsByUserIdAndAchievementId(Long userId, String achievementId);

    @Query("select ua.achievementId from UserAchievement ua where ua.user.id = :userId")
    Set<String> findAchievementIdByUserId(@Param("userId") Long userId);
}
